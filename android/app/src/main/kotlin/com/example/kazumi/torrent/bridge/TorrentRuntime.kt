package com.example.kazumi.torrent

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.SystemClock
import org.json.JSONObject
import java.io.File
import java.time.LocalDate
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Owns process-local leases, the serialized engine worker and Android network policy. */
internal class TorrentRuntime private constructor(private val app: Context) {
    private val worker = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "KazumiTorrent").apply { isDaemon = true }
    }
    private val prefs = app.getSharedPreferences("enhanced_torrent_v1", Context.MODE_PRIVATE)
    private val root = File(app.noBackupFilesDir, "enhanced_torrent")
    private val connectivity = app.getSystemService(ConnectivityManager::class.java)
    private val observers = mutableMapOf<String, Observer>()
    private val leases = mutableMapOf<String, Playback>()
    private val previews = mutableMapOf<String, Preview>()
    private val records = mutableMapOf<String, TaskRecord>()
    private var range: RangeServer? = null
    private var engine: NativeTorrentEngine? = null
    private var foreground = false
    private var foregroundSince = 0L
    private var settings = TorrentSettings.read(prefs.getString("settings", null))
    private var activePolicy: TorrentPolicy? = null
    private var seq = 0L
    private var budgetDay = prefs.getString("budgetDay", null) ?: ""
    private var dailyBytes = prefs.getLong("dayBytes", 0).coerceAtLeast(0L)
    private var lastTraffic = 0L to 0L
    private var lastBudgetSave = 0L
    private var snapshotError: String? = null

    private data class Observer(val session: String, val sink: (Map<String, Any?>) -> Unit)
    private data class Playback(val owner: String, val taskId: String, val range: RangeLease?)
    private data class Preview(val owner: String, val expiresAt: Long, val request: String)
    private data class TaskRecord(val seriesId: String, val episode: String, val createdAt: Long) {
        fun toJson() = JSONObject(mapOf("seriesId" to seriesId, "episode" to episode, "createdAt" to createdAt))
        fun toMap() = mapOf("seriesId" to seriesId, "episode" to episode, "createdAt" to createdAt)
    }

    init {
        restoreRecords()
        try {
            connectivity.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) = networkChanged()
                override fun onLost(network: Network) = networkChanged()
                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = networkChanged()
            })
        } catch (_: RuntimeException) { /* Policy still evaluates network on each tick. */ }
        worker.scheduleWithFixedDelay({ safeTick() }, 0, 1, TimeUnit.SECONDS)
    }

    internal fun execute(action: () -> Unit) { worker.execute(action) }
    private fun networkChanged() { execute { safeTick() } }

    fun setForeground(value: Boolean) = execute {
        foreground = value
        foregroundSince = SystemClock.elapsedRealtime()
        if (!value) {
            accountTraffic()
            saveBudget(force = true)
        }
        safeTick()
    }

    fun userPauseAll() = execute {
        foreground = false
        if (engine != null || records.isNotEmpty()) runCatching {
            val native = native()
            native.snapshots().filter { it.id in records && it.state != "complete" }.forEach { native.pause(it.id) }
            previews.keys.toList().forEach { discardPreview(it) }
        }
        safeTick()
    }

    fun suspendForSystem() = execute {
        foreground = false
        safeTick()
        saveBudget(force = true)
    }

    fun observe(owner: String, session: String, sink: (Map<String, Any?>) -> Unit) = execute {
        observers[owner] = Observer(session, sink)
        safeTick()
    }

    fun unobserve(owner: String) = execute { observers.remove(owner) }

    fun dropOwner(owner: String) = execute {
        observers.remove(owner)
        leases.filterValues { it.owner == owner }.keys.toList().forEach { release(it, owner) }
        previews.filterValues { it.owner == owner }.keys.toList().forEach { discardPreview(it) }
    }

    private fun native(): NativeTorrentEngine {
        engine?.let { return it }
        if (!root.isDirectory && !root.mkdirs()) throw TorrentFault("STORAGE_FAILED")
        val opened = NativeTorrentEngine(root)
        try {
            // Keep selected data if the Android annotation store was interrupted or lost.
            // Only a metadata-only, unpinned preview can be discarded automatically.
            var recovered = false
            // Reconcile only a proven delete; an unavailable/corrupt index is not deletion.
            if (records.keys.removeAll { opened.wasRemoved(it) }) recovered = true
            opened.snapshots().filter { it.id !in records }.forEach { task ->
                if (task.files.isEmpty() && !task.pinned) {
                    opened.remove(task.id, deleteData = false)
                } else {
                    records[task.id] = TaskRecord("", "", 0)
                    runCatching { opened.pause(task.id) }
                    recovered = true
                }
            }
            if (recovered) runCatching { persistRecords() }
        } catch (failure: Throwable) {
            opened.close()
            throw failure
        }
        engine = opened
        applyPolicy()
        return opened
    }

    private fun restoreRecords() {
        runCatching {
            val table = JSONObject(prefs.getString("tasks", "{}") ?: "{}")
            for (id in table.keys()) {
                val obj = table.optJSONObject(id) ?: continue
                records[id] = TaskRecord(obj.optString("seriesId"), obj.optString("episode"), obj.optLong("createdAt"))
            }
        }
    }

    private fun persistRecords() {
        val table = JSONObject(records.mapValues { it.value.toJson() })
        if (!prefs.edit().putString("tasks", table.toString()).commit()) throw TorrentFault("STORAGE_FAILED")
    }

    private fun registerTask(id: String, args: BridgeArgs) {
        if (records.size >= MAX_TASKS) throw TorrentFault("TOO_MANY_TASKS")
        val record = TaskRecord(args.text("seriesId", 128, true), args.text("episode", 2048, true), System.currentTimeMillis())
        records[id] = record
        try { persistRecords() } catch (error: TorrentFault) { records.remove(id); throw error }
    }

    private fun dropRecord(id: String) {
        records.remove(id)
        persistRecords()
    }

    private fun requireEnabled() {
        if (!settings.enabled) throw TorrentFault("BT_DISABLED")
    }

    private fun requireTask(id: String): NativeTorrentEngine {
        if (id !in records) throw TorrentFault("TASK_NOT_FOUND")
        return native()
    }

    private fun networkReason(requireForeground: Boolean = true): String? {
        if (!settings.enabled) return "BT_DISABLED"
        if (requireForeground && !foreground) return "FOREGROUND_REQUIRED"
        val capabilities = try { connectivity.getNetworkCapabilities(connectivity.activeNetwork) }
            catch (_: RuntimeException) { null }
        if (capabilities == null || !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return "OFFLINE"
        if (!settings.allowMetered && !capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) return "METERED_NETWORK"
        if (settings.dailyMiB != 0L && dailyBytes >= settings.dailyMiB * MIB) return "DAILY_LIMIT"
        return null
    }

    private fun applyPolicy() {
        val opened = engine ?: return
        val policy = TorrentPolicy(
            networkAllowed = networkReason() == null,
            uploadWhileDownloading = settings.upload,
            seedAfterCompletion = settings.seeding,
            uploadLimitBytes = settings.uploadKiB * 1024,
            downloadLimitBytes = settings.downloadKiB * 1024,
            maxActive = settings.maxActive,
            minFreeBytes = 256L * MIB,
            playbackPrefetch = settings.prefetch,
        )
        if (policy != activePolicy) {
            opened.applyPolicy(policy)
            activePolicy = policy
        }
    }

    private fun accountTraffic() {
        val today = LocalDate.now().toString()
        if (today != budgetDay) {
            budgetDay = today
            dailyBytes = 0
            saveBudget(force = true)
        }
        val traffic = engine?.payloadTraffic() ?: return
        val down = (traffic.first - lastTraffic.first).coerceAtLeast(0)
        val up = (traffic.second - lastTraffic.second).coerceAtLeast(0)
        lastTraffic = traffic
        dailyBytes = dailyBytes.coerceAtMost(Long.MAX_VALUE - down) + down
        dailyBytes = dailyBytes.coerceAtMost(Long.MAX_VALUE - up) + up
        saveBudget(force = false)
    }

    private fun saveBudget(force: Boolean) {
        val now = SystemClock.elapsedRealtime()
        if (force || (foreground && now - lastBudgetSave >= 2000L)) {
            if (prefs.edit().putString("budgetDay", budgetDay).putLong("dayBytes", dailyBytes).commit()) {
                lastBudgetSave = now
            }
        }
    }

    private fun safeTick() {
        val now = SystemClock.elapsedRealtime()
        try {
            if (foreground || records.isNotEmpty()) native()
            accountTraffic()
            applyPolicy()
            previews.filterValues { now >= it.expiresAt }.keys.toList().forEach { discardPreview(it) }
            val tasks = engine?.snapshots().orEmpty()
            snapshotError = null
            dispatchSnapshot(tasks)
            val busy = tasks.any {
                it.id in previews || (it.id in records &&
                    (it.state in ACTIVE_STATES || (it.state == "complete" && settings.seeding)))
            }
            if (foreground && (!settings.enabled || (!busy && now - foregroundSince > 20000L))) {
                foreground = false
                applyPolicy()
                saveBudget(force = true)
                TorrentService.end(app)
            }
        } catch (error: Throwable) {
            snapshotError = faultCode(error)
            dispatchSnapshot(emptyList())
        }
    }

    private fun dispatchSnapshot(tasks: List<TorrentSnapshot>) {
        if (observers.isEmpty()) return
        val shared = state(tasks)
        val sequence = ++seq
        observers.forEach { (owner, observer) ->
            val pending = tasks.mapNotNull { task ->
                if (previews[task.id]?.owner == owner) taskMap(task, includeMetadata = true) else null
            }
            observer.sink(event(observer.session, sequence, "snapshot", shared + mapOf("previews" to pending)))
        }
    }

    private fun event(session: String, seq: Long, type: String, data: Map<String, Any?>) = mapOf(
        "version" to TorrentBridge.VERSION, "sessionId" to session, "seq" to seq, "type" to type, "data" to data,
    )

    private fun state(tasks: List<TorrentSnapshot>) = mapOf(
        "settings" to settings.toMap(), "status" to networkReason(), "dailyBytes" to dailyBytes,
        "engineError" to snapshotError, "tasks" to tasks.mapNotNull {
            if (it.id in records) taskMap(it, includeMetadata = false) else null
        },
    )

    private fun metadataMap(info: TorrentMetadata, selected: Set<Int>? = null) = mapOf(
        "name" to displayName(info.name),
        "files" to info.files.asSequence().filter { !it.pad && (selected == null || it.index in selected) }
            .map { mapOf("index" to it.index, "name" to displayName(it.name), "length" to it.length) }.toList(),
    )

    private fun taskMap(task: TorrentSnapshot, includeMetadata: Boolean): Map<String, Any?> = mapOf(
        "id" to task.id, "state" to task.state, "metadata" to task.metadata?.let {
            metadataMap(it, if (includeMetadata) null else task.files)
        },
        "downloaded" to task.downloaded, "total" to task.total, "uploaded" to task.uploaded,
        "downRate" to task.downRate, "upRate" to task.upRate, "pinned" to task.pinned,
        "inUse" to leases.values.any { it.taskId == task.id },
        "error" to task.error?.let(::safeEngineCode),
        "record" to records[task.id]?.toMap(),
    )

    private fun safeEngineCode(raw: String): String {
        when (raw) {
            "Insufficient free storage" -> return "NO_SPACE"
            "Metadata not found in time" -> return "METADATA_TIMEOUT"
            "No recent download progress" -> return "NO_PEERS"
        }
        val value = raw.uppercase().replace(Regex("[^A-Z0-9_]"), "_")
        return if (value in SAFE_ERRORS) value else "TRANSFER_FAILED"
    }

    private fun discardPreview(id: String) {
        if (previews.remove(id) != null) runCatching { engine?.remove(id, deleteData = true) }
    }

    private fun release(id: String, owner: String) {
        val item = leases[id] ?: return
        if (item.owner == owner) {
            leases.remove(id)
            item.range?.close()
            if (leases.values.none { it.range != null }) {
                range?.close()
                range = null
            }
        }
    }

    private fun ensureNotPlaying(id: String) {
        if (leases.values.any { it.taskId == id }) throw TorrentFault("IN_USE")
    }

    private fun snapshot(id: String, native: NativeTorrentEngine): TorrentSnapshot =
        native.snapshots().firstOrNull { it.id == id } ?: throw TorrentFault("TASK_NOT_FOUND")

    private fun assets(): List<Map<String, Any?>> {
        val native = engine ?: if (records.isEmpty() && !root.isDirectory) return emptyList() else native()
        return native.snapshots().filter { it.id in records && it.state == "complete" }.flatMap { task ->
            task.metadata?.files.orEmpty().filter { it.index in task.files && !it.pad }.mapNotNull { file ->
                val completed = native.completedFile(task.id, file.index) ?: return@mapNotNull null
                mapOf(
                    "taskId" to task.id, "fileIndex" to file.index, "title" to displayName(file.name),
                    "length" to file.length, "uri" to completed.toURI().toString(), "pinned" to task.pinned,
                    "record" to records[task.id]?.toMap(),
                )
            }
        }
    }

    private fun prepare(owner: String, args: BridgeArgs): Map<String, Any?> {
        val id = args.id("id")
        val native = requireTask(id)
        val task = snapshot(id, native)
        val index = args.number("fileIndex", -1, 1_000_000, -1).toInt().let {
            if (it == -1 && task.files.size == 1) task.files.first() else it
        }
        val file = task.metadata?.files?.firstOrNull { !it.pad && it.index == index && index in task.files }
            ?: throw TorrentFault("FILE_NOT_SELECTED")
        val complete = native.completedFile(id, index)
        if (complete == null && args.flag("completeOnly")) throw TorrentFault("NOT_VERIFIED")
        val token = UUID.randomUUID().toString()
        if (leases.size >= 8) throw TorrentFault("TOO_MANY_PLAYBACKS")
        val handle = if (complete != null) null else {
            requireEnabled()
            networkReason()?.let { throw TorrentFault(it) }
            if (task.state in setOf("paused", "error")) throw TorrentFault("RESUME_REQUIRED")
            val server = range ?: RangeServer().also { range = it }
            server.open(native.pieceSource(id, index)) { error ->
                execute {
                    if (token in leases) observers[owner]?.let {
                        it.sink(event(it.session, ++seq, "readFailure", mapOf("id" to id, "code" to error.name)))
                    }
                }
            }
        }
        leases[token] = Playback(owner, id, handle)
        return mapOf(
            "leaseId" to token, "fileIndex" to index, "title" to displayName(file.name),
            "uri" to (complete?.toURI()?.toString() ?: handle?.url), "complete" to (complete != null),
            "record" to records[id]?.toMap(),
        )
    }

    fun command(owner: String, method: String, args: BridgeArgs): Any? {
        return when (method) {
            "state" -> {
                if (records.isNotEmpty() || root.isDirectory) native()
                state(engine?.snapshots().orEmpty())
            }
            "settings" -> {
                val incoming = TorrentSettings.fromArgs(args)
                if (!prefs.edit().putString("settings", JSONObject(incoming.toMap()).toString()).commit()) {
                    throw TorrentFault("STORAGE_FAILED")
                }
                settings = incoming
                if (!settings.enabled) {
                    previews.keys.toList().forEach { discardPreview(it) }
                    leases.filterValues { it.range != null }.toList().forEach { (key, item) -> release(key, item.owner) }
                }
                safeTick()
                settings.toMap()
            }
            "inspect" -> {
                requireEnabled()
                metadataMap(NativeTorrentEngine.inspectTorrent(args.metainfo()))
            }
            "checkMetadataNetwork" -> {
                accountTraffic()
                networkReason(requireForeground = false)?.let { throw TorrentFault(it) }
                null
            }
            "preview" -> {
                requireEnabled()
                networkReason(requireForeground = false)?.let { throw TorrentFault(it) }
                if (previews.size >= 3) throw TorrentFault("TOO_MANY_TASKS")
                val id = UUID.randomUUID().toString()
                val magnet = args.text("magnet", 16384)
                if (!magnet.startsWith("magnet:?", ignoreCase = true)) throw TorrentFault("INVALID_MAGNET")
                val preview = Preview(owner, SystemClock.elapsedRealtime() + PREVIEW_TTL, args.id("requestId"))
                previews[id] = preview
                try { taskMap(native().addMagnet(id, magnet), includeMetadata = true) }
                catch (failure: Throwable) { discardPreview(id); throw failure }
            }
            "previewState" -> {
                val id = args.id("id")
                if (previews[id]?.owner != owner) throw TorrentFault("PREVIEW_EXPIRED")
                taskMap(snapshot(id, native()), includeMetadata = true)
            }
            "cancelPreview" -> {
                val id = args.id("id")
                if (previews[id]?.owner == owner) discardPreview(id)
                null
            }
            "cancelRequest" -> {
                val request = args.id("targetRequestId")
                previews.filterValues { it.owner == owner && it.request == request }.keys.toList().forEach { discardPreview(it) }
                null
            }
            "create" -> {
                requireEnabled()
                val id = UUID.randomUUID().toString()
                val files = args.files()
                val metainfo = args.metainfo()
                val opened = native()
                registerTask(id, args)
                try { taskMap(opened.addTorrent(id, metainfo, files), includeMetadata = false) }
                catch (failure: Throwable) { dropRecord(id); throw failure }
            }
            "select" -> {
                requireEnabled()
                val id = args.id("id")
                if (previews[id]?.owner != owner) throw TorrentFault("PREVIEW_EXPIRED")
                val files = args.files()
                registerTask(id, args)
                try {
                    val task = native().selectFiles(id, files)
                    previews.remove(id)
                    taskMap(task, includeMetadata = false)
                } catch (failure: Throwable) {
                    dropRecord(id)
                    throw failure
                }
            }
            "pause", "resume", "verify", "pin" -> {
                val id = args.id("id")
                val native = requireTask(id)
                when (method) {
                    "pause" -> native.pause(id)
                    "resume" -> { requireEnabled(); native.resume(id) }
                    "verify" -> { ensureNotPlaying(id); native.verify(id) }
                    "pin" -> {
                        native.pin(id, args.flag("pinned", true))
                        if (args.flag("pinned", true) && settings.enabled && snapshot(id, native).state != "complete") {
                            native.resume(id)
                        }
                    }
                }
                null
            }
            "remove" -> {
                val id = args.id("id")
                val native = requireTask(id)
                ensureNotPlaying(id)
                if (!args.flag("cacheOnly") && args.flag("confirmedPinned") && native.wasRemoved(id)) {
                    dropRecord(id)
                    return true
                }
                val task = snapshot(id, native)
                if (task.pinned && !args.flag("confirmedPinned")) throw TorrentFault("PINNED")
                if (args.flag("cacheOnly")) {
                    val index = args.number("fileIndex", 0, 1_000_000).toInt()
                    if (task.pinned || task.state != "complete" || settings.seeding ||
                        index !in task.files || task.files.any { native.completedFile(id, it) == null }) return false
                }
                native.remove(id, deleteData = true)
                dropRecord(id)
                true
            }
            "assets" -> assets()
            "prepare" -> prepare(owner, args)
            "release" -> { release(args.id("leaseId"), owner); null }
            else -> throw TorrentFault("UNKNOWN_METHOD")
        }
    }

    companion object {
        private const val MIB = 1048576L
        private const val MAX_TASKS = 256
        private const val PREVIEW_TTL = 5 * 60 * 1000L
        private val ACTIVE_STATES = setOf("metadata", "selecting", "queued", "downloading", "checking", "blocked")
        private val SAFE_ERRORS = setOf("NO_SPACE", "STORAGE_FULL", "STORAGE_FAILED", "NETWORK_BLOCKED", "NO_PEERS", "NOT_VERIFIED", "DISK_FULL", "TORRENT_ERROR", "METADATA_TIMEOUT")
        private var singleton: TorrentRuntime? = null
        @Synchronized fun get(context: Context): TorrentRuntime =
            singleton ?: TorrentRuntime(context.applicationContext).also { singleton = it }

        private fun displayName(path: String): String = path.substringAfterLast('/').substringAfterLast('\\')
            .filterNot { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }
            .take(240).ifBlank { "未命名文件" }
    }
}
