package com.example.kazumi.torrent

import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.libtorrent4j.AddTorrentParams
import org.libtorrent4j.AlertListener
import org.libtorrent4j.Entry
import org.libtorrent4j.Priority
import org.libtorrent4j.SessionManager
import org.libtorrent4j.SessionParams
import org.libtorrent4j.SettingsPack
import org.libtorrent4j.StatsMetric
import org.libtorrent4j.StorageMode
import org.libtorrent4j.TorrentFlags
import org.libtorrent4j.TorrentHandle
import org.libtorrent4j.TorrentInfo
import org.libtorrent4j.TorrentStatus
import org.libtorrent4j.alerts.Alert
import org.libtorrent4j.alerts.AlertType
import org.libtorrent4j.alerts.SessionStatsAlert
import org.libtorrent4j.alerts.SaveResumeDataAlert
import org.libtorrent4j.alerts.TorrentAlert
import org.libtorrent4j.swig.error_code
import org.libtorrent4j.swig.libtorrent
import org.libtorrent4j.swig.settings_pack
import org.libtorrent4j.swig.tcp_endpoint

data class TorrentPolicy(
    val networkAllowed: Boolean = false,
    val uploadWhileDownloading: Boolean = false,
    val seedAfterCompletion: Boolean = false,
    val uploadLimitBytes: Int = 65_536,
    val downloadLimitBytes: Int = 0,
    val maxActive: Int = 2,
    val minFreeBytes: Long = 268_435_456L,
    val playbackPrefetch: Boolean = false,
)

data class TorrentSnapshot(
    val id: String,
    val metadata: TorrentMetadata?,
    val files: Set<Int>,
    val state: String,
    val downloaded: Long,
    val total: Long,
    val downRate: Int,
    val upRate: Int,
    val uploaded: Long,
    val pinned: Boolean,
    val error: String?,
)

/** Owns one native session. Call public commands from a worker, never the UI thread. */
class NativeTorrentEngine(root: File, private val offlineTest: Boolean = false, private val testPort: Int = 0) : Closeable {
    companion object {
        fun inspectTorrent(bytes: ByteArray): TorrentMetadata = importTorrent(bytes).metadata
    }

    private val lock = Object()
    private val store = TorrentTaskStore(root)
    private val tasks = LinkedHashMap<String, Task>()
    private data class Removal(val task: Task, var detached: Boolean = false)
    private val removals = HashMap<String, Removal>()
    private val pendingCleanup = HashMap<String, TorrentTaskRecord>()
    private val session = SessionManager(false)
    private val worker = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "kazumi-torrent-scheduler").apply { isDaemon = true }
    }
    private var policy = TorrentPolicy()
    private var uploadEnabled = false
    private var closed = false
    private var traffic = 0L to 0L
    private var lastStats = 0L

    private class Task(
        val record: TorrentTaskRecord,
        var identity: Set<String>,
        val handle: TorrentHandle,
        val data: File,
        var metadata: TorrentMetadata?,
        var info: TorrentInfo?,
    ) {
        var error: String? = null
        var active = false
        var checking = false
        var recheckRequested = false
        var checked = false
        var complete = false
        var flushInFlight = false
        var completionFlush = false
        var flushGeneration = 0L
        var downloads = 0L
        var downRate = 0
        var upRate = 0
        var uploads = 0L
        var lastAdvance = System.nanoTime()
        var lowSpace = false
        var needsMetadataSave = false
        var lastSaveRequest = 0L
        var readEpoch = 0L
        var selectedEpoch = 0L
        var lastRead = 0L
        val deadlineRefs = HashMap<Int, Int>()
    }

    init {
        require(testPort in 0..65_535 && (offlineTest || testPort == 0))
        session.addListener(object : AlertListener {
            override fun types(): IntArray = watchedAlerts().map { it.swig() }.toIntArray()
            override fun alert(alert: Alert<*>) { onAlert(alert) }
        })
        val start = SessionParams(torrentSessionSettings(offlineTest, testPort))
        // The POSIX/portable libtorrent backend also avoids writable mmap for sparse media.
        start.setPosixDiskIO()
        session.start(start)
        session.swig().set_ip_filter(torrentIpFilter(offlineTest))
        session.swig().set_peer_class_filter(torrentPeerClasses())
        synchronized(lock) {
            val persisted = store.load()
            val pendingRecords = persisted.associateBy { it.id }
            for (id in store.pendingRemovals()) {
                try { store.finishRemoval(id) } catch (_: Exception) {
                    pendingCleanup[id] = pendingRecords[id] ?: TorrentTaskRecord(id, null, emptyList(), pinned = true)
                }
            }
            for (record in persisted) {
                // The in-memory list predates cleanup. A replayed deletion is final.
                if (store.wasRemoved(record.id) || store.hasRemovalIntent(record.id)) continue
                try { attach(record) }
                catch (_: Exception) { /* leave unreadable data untouched */ }
            }
            tick()
        }
        worker.scheduleWithFixedDelay({
            synchronized(lock) { if (!closed) tick() }
        }, 200L, 200L, TimeUnit.MILLISECONDS)
    }

    fun addTorrent(id: String, bytes: ByteArray, files: Set<Int>): TorrentSnapshot = synchronized(lock) {
        ensureOpen()
        val imported = importTorrent(bytes)
        rejectDuplicate(hashes(imported.info.infoHashes().swig()))
        checkAvailableId(id)
        requireSelection(imported.metadata, files)
        val record = TorrentTaskRecord(id, null, imported.trackers, files.toSet())
        val task = attach(record, imported = imported)
        tick()
        snapshot(task)
    }

    fun addMagnet(id: String, magnet: String): TorrentSnapshot = synchronized(lock) {
        ensureOpen()
        val imported = importMagnet(magnet)
        rejectDuplicate(imported.hashes)
        checkAvailableId(id)
        val task = attach(TorrentTaskRecord(id, imported.locator, imported.trackers), magnet = imported)
        tick()
        snapshot(task)
    }

    fun selectFiles(id: String, files: Set<Int>): TorrentSnapshot = synchronized(lock) {
        val task = get(id)
        val metadata = requireNotNull(task.metadata) { "Torrent metadata is not ready" }
        requireSelection(metadata, files)
        val old = task.record.files
        if (old != files) {
            task.record.files = files.toSet()
            try { store.save(task.record) } catch (e: Exception) { task.record.files = old; throw e }
            invalidateReads(task)
            task.selectedEpoch++
            setActive(task, false)
            task.handle.prioritizeFiles(filePriorities(metadata, files))
            task.handle.unsetFlags(TorrentFlags.UPLOAD_MODE)
            task.complete = false
            task.completionFlush = false
            task.downloads = 0
            task.lastAdvance = System.nanoTime()
        }
        tick()
        snapshot(task)
    }

    fun snapshots(): List<TorrentSnapshot> = synchronized(lock) {
        ensureOpen()
        tasks.values.map(::snapshot) + pendingCleanup.values.map {
            TorrentSnapshot(it.id, null, it.files, "error", 0, 0, 0, 0, 0, it.pinned, "STORAGE_FAILED")
        }
    }

    fun pause(id: String) = setPause(id, true)
    fun resume(id: String) = setPause(id, false)

    private fun setPause(id: String, paused: Boolean) = synchronized(lock) {
        val task = get(id)
        val previous = task.record.paused
        task.record.paused = paused
        try { store.save(task.record) } catch (e: Exception) { task.record.paused = previous; throw e }
        if (!paused) {
            task.error = null
            task.lastAdvance = System.nanoTime()
            if (task.metadata != null && task.handle.status(true).errorCode().isError) task.recheckRequested = true
        }
        tick()
    }

    fun verify(id: String) = synchronized(lock) {
        val task = get(id)
        require(task.metadata != null) { "Torrent metadata is not ready" }
        task.error = null
        task.recheckRequested = true
        task.complete = false
        task.completionFlush = false
        invalidateReads(task)
        tick()
    }

    fun pin(id: String, pinned: Boolean = true) = synchronized(lock) {
        val task = get(id)
        require(task.record.files.isNotEmpty()) { "Select files before saving" }
        val previous = task.record.pinned
        task.record.pinned = pinned
        try { store.save(task.record) } catch (e: Exception) { task.record.pinned = previous; throw e }
        tick()
    }

    fun remove(id: String, deleteData: Boolean) = synchronized(lock) {
        ensureOpen()
        store.checkId(id)
        val task = tasks[id]
        var removal = removals[id]
        if (task != null) {
            store.markRemoval(id, deleteData)
            removal = Removal(task)
            removals[id] = removal
            pendingCleanup[id] = task.record
            tasks.remove(id)
            invalidateReads(task)
            task.handle.pause()
            session.remove(task.handle)
            tick()
        } else if (removal == null && !store.hasRemovalIntent(id)) {
            if (store.wasRemoved(id)) return@synchronized
            throw IllegalArgumentException("Torrent task not found")
        }
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(8)
        while (removal != null && !removal.detached) {
            if (closed || System.nanoTime() >= deadline) throw IOException("Torrent cleanup has not yet been acknowledged")
            try { lock.wait(100) } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                throw IOException("Torrent cleanup interrupted; retry removal")
            }
        }
        try { store.finishRemoval(id) } catch (_: Exception) {
            throw IOException("Private torrent files could not be fully cleaned up; retry removal")
        }
        removals.remove(id)
        pendingCleanup.remove(id)
    }

    fun applyPolicy(policy: TorrentPolicy) = synchronized(lock) {
        ensureOpen()
        require(policy.maxActive in 1..16 && policy.minFreeBytes >= 0L &&
            policy.uploadLimitBytes > 0 && policy.downloadLimitBytes >= 0) { "Invalid torrent policy" }
        val previous = this.policy
        this.policy = policy
        if (!policy.networkAllowed || previous.uploadWhileDownloading && !policy.uploadWhileDownloading ||
            previous.seedAfterCompletion && !policy.seedAfterCompletion) {
            // Disconnect already unchoked peers before enabling any newly permitted work.
            tasks.values.forEach { setActive(it, false) }
        }
        session.applySettings(networkSettings(policy, offlineTest, testPort))
        tick()
    }

    fun payloadTraffic(): Pair<Long, Long> = synchronized(lock) { ensureOpen(); traffic }

    internal fun wasRemoved(id: String): Boolean = synchronized(lock) {
        ensureOpen()
        store.wasRemoved(id) && !store.hasRemovalIntent(id)
    }

    fun completedFile(id: String, fileIndex: Int): File? = synchronized(lock) {
        ensureOpen()
        val task = tasks[id] ?: return null
        if (!task.complete || task.checking || task.recheckRequested || task.error != null) return null
        val file = selectedFile(task, fileIndex)
        val path = ownedChild(task.data, file.name)
        return path.takeIf { isRegularOwned(it) && it.length() == file.length }
    }

    fun pieceSource(id: String, fileIndex: Int): PieceSource = synchronized(lock) {
        val task = get(id)
        val file = selectedFile(task, fileIndex)
        val info = checkNotNull(task.info)
        val pieceLength = info.pieceLength()
        val fileOffset = info.files().fileOffset(fileIndex)
        val filePath = ownedChild(task.data, file.name)
        val epoch = task.selectedEpoch
        object : PieceSource {
            override val length: Long = file.length
            override val contentType: String = mediaType(file.name)
            override fun readAt(offset: Long, destination: ByteArray, destinationOffset: Int,
                byteCount: Int, context: PieceReadContext): Int =
                readPiece(task, epoch, filePath, this.length, fileOffset,
                    pieceLength, offset, destination, destinationOffset, byteCount, context)
        }
    }

    fun testListenPort(): Int = synchronized(lock) {
        check(offlineTest)
        ensureOpen()
        session.swig().listen_port()
    }

    fun connectTestPeer(id: String, address: String, port: Int) = synchronized(lock) {
        check(offlineTest && address == "127.0.0.1" && port in 1024..65_535)
        val ip = org.libtorrent4j.swig.address.from_string(address, error_code())
        get(id).handle.swig().connect_peer(tcp_endpoint(ip, port))
    }

    fun injectTestPiece(id: String, piece: Int, bytes: ByteArray) = synchronized(lock) {
        check(offlineTest)
        val task = get(id)
        val info = checkNotNull(task.info)
        require(piece in 0 until info.numPieces() && bytes.size == info.pieceSize(piece))
        task.handle.addPiece(piece, bytes, TorrentHandle.OVERWRITE_EXISTING)
    }

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
            tasks.values.forEach { invalidateReads(it); setActive(it, false) }
            session.pause()
            lock.notifyAll()
        }
        worker.shutdownNow()
        session.stop()
    }

    private fun attach(record: TorrentTaskRecord, imported: ImportedTorrent? = null, magnet: ImportedMagnet? = null): Task {
        val files = imported ?: store.metadata(record.id)?.let(::importTorrent)
        val link = if (files == null) magnet ?: record.magnet?.let(::importMagnet) else null
        val metadata = files?.metadata
        val identity = files?.let { hashes(it.info.infoHashes().swig()) } ?: checkNotNull(link).hashes
        rejectDuplicate(identity)
        if (metadata != null && record.files.isNotEmpty()) requireSelection(metadata, record.files)
        val save = store.data(record.id)
        if (metadata != null) checkPrivatePaths(save, metadata)
        val params: AddTorrentParams = files?.params ?: checkNotNull(link).params
        params.savePath = save.absolutePath
        params.storageMode = StorageMode.STORAGE_MODE_SPARSE
        params.trackers = if (offlineTest) emptyList() else record.trackers.mapNotNull(::safeTracker)
        params.trackerTiers = params.trackers.indices.toList()
        params.urlSeeds = emptyList()
        params.setDhtNodes(emptyList())
        params.peers(emptyList())
        params.bannedPeers(emptyList())
        params.maxConnections = 48
        params.flags = TorrentFlags.PAUSED.or_(TorrentFlags.APPLY_IP_FILTER).or_(TorrentFlags.DUPLICATE_IS_ERROR)
            .or_(TorrentFlags.DISABLE_LSD).or_(TorrentFlags.DISABLE_PEX)
            .let { if (metadata == null || record.files.isEmpty()) it.or_(TorrentFlags.DEFAULT_DONT_DOWNLOAD).or_(TorrentFlags.UPLOAD_MODE) else it }
        if (metadata != null) params.filePriorities(filePriorities(metadata, record.files))
        val error = error_code()
        val result = session.swig().add_torrent(params.swig(), error)
        require(!error.failed() && result.is_valid()) { "Could not add the torrent (it may already exist)" }
        val task = Task(record, identity, TorrentHandle(result), save, metadata, files?.info)
        try {
            if (imported != null) store.saveMetadata(record.id, imported.bytes)
            store.save(record)
        } catch (e: Exception) {
            session.remove(task.handle)
            throw e
        }
        tasks[record.id] = task
        if (metadata != null) {
            task.checking = true
            // Stay disconnected until native validation has checked the existing storage.
            prepareOfflineCheck(task)
            task.handle.setFlags(TorrentFlags.STOP_WHEN_READY, TorrentFlags.STOP_WHEN_READY)
            task.handle.resume()
        }
        return task
    }

    private fun prepareOfflineCheck(task: Task) {
        // Checking must run even while the engine network gate is closed. upload_mode
        // prevents payload downloads and disable_dht + empty trackers prevent announcements.
        task.handle.setFlags(TorrentFlags.UPLOAD_MODE.or_(TorrentFlags.DISABLE_DHT),
            TorrentFlags.UPLOAD_MODE.or_(TorrentFlags.DISABLE_DHT))
        task.handle.replaceTrackers(emptyList())
        task.handle.unsetFlags(TorrentFlags.STOP_WHEN_READY)
    }

    private fun finishCheck(task: Task) {
        task.handle.pause()
        task.handle.unsetFlags(TorrentFlags.STOP_WHEN_READY)
        task.active = false
        task.checking = false
        task.checked = true
        if (task.record.files.isNotEmpty()) task.handle.unsetFlags(TorrentFlags.UPLOAD_MODE)
        task.handle.unsetFlags(TorrentFlags.DISABLE_DHT)
        if (!offlineTest) restoreTrackers(task)
        task.lastAdvance = System.nanoTime()
    }

    private fun restoreTrackers(task: Task) {
        task.handle.replaceTrackers(task.record.trackers.mapNotNull(::safeTracker).mapIndexed { index, url ->
            org.libtorrent4j.AnnounceEntry(url).apply { tier(index.toShort()) }
        })
    }

    private fun onAlert(alert: Alert<*>) {
        synchronized(lock) {
            if (closed) return
            if (alert is SessionStatsAlert) {
                traffic = maxOf(traffic.first, alert.value(StatsMetric.NET_RECV_PAYLOAD_BYTES_COUNTER_INDEX)) to
                    maxOf(traffic.second, alert.value(StatsMetric.NET_SENT_PAYLOAD_BYTES_COUNTER_INDEX))
                return
            }
            if (alert !is TorrentAlert<*>) return
            val handle = alert.handle()
            if (alert.type() == AlertType.TORRENT_REMOVED) {
                removals.values.firstOrNull { it.task.handle == handle }?.detached = true
                lock.notifyAll()
                return
            }
            val task = tasks.values.firstOrNull { it.handle == handle } ?: return
            try {
                when (alert.type()) {
                    AlertType.CACHE_FLUSHED -> {
                        task.flushInFlight = false
                        task.flushGeneration++
                        if (task.completionFlush && task.checked && !task.checking && !task.recheckRequested) {
                            task.completionFlush = false
                            task.complete = allSelectedVerified(task, task.handle.status(true))
                        }
                    }
                    AlertType.TORRENT_CHECKED -> if (task.checking) finishCheck(task)
                    AlertType.METADATA_RECEIVED -> acceptMetadata(task)
                    AlertType.SAVE_RESUME_DATA -> if (alert is SaveResumeDataAlert) saveMagnetMetadata(task, alert.params())
                    AlertType.FILE_ERROR, AlertType.TORRENT_ERROR -> fail(task, "Torrent storage or transfer error")
                    else -> Unit
                }
            } catch (_: Exception) { fail(task, "Torrent metadata or storage could not be processed") }
            lock.notifyAll()
        }
    }

    private fun acceptMetadata(task: Task) {
        if (task.metadata != null) return
        setActive(task, false)
        val info = requireNotNull(task.handle.torrentFile())
        val identity = hashes(info.infoHashes().swig())
        require(identity.containsAll(task.identity)) { "Magnet metadata identity mismatch" }
        rejectDuplicate(identity, except = task)
        val metadata = readMetadata(info)
        checkPrivatePaths(task.data, metadata)
        task.identity = identity
        task.metadata = metadata
        task.info = info
        task.checked = true
        task.handle.prioritizeFiles(filePriorities(metadata, task.record.files))
        task.needsMetadataSave = true
        requestMetadataSave(task)
        if (task.record.files.isNotEmpty()) {
            task.handle.unsetFlags(TorrentFlags.UPLOAD_MODE)
            task.recheckRequested = true
        }
    }

    private fun requestMetadataSave(task: Task) {
        task.lastSaveRequest = System.nanoTime()
        task.handle.saveResumeData(TorrentHandle.SAVE_INFO_DICT.or_(TorrentHandle.FLUSH_DISK_CACHE))
    }

    private fun saveMagnetMetadata(task: Task, params: AddTorrentParams) {
        if (!task.needsMetadataSave) return
        // libtorrent can serialize a v2 info dictionary before all Merkle piece layers are present.
        // If that is not a self-contained torrent yet, retain the sanitized magnet and retry.
        val serialized = try {
            val flags = libtorrent.getAllow_missing_piece_layer().or_(libtorrent.getNo_http_seeds())
            Entry(libtorrent.write_torrent_file(params.swig(), flags)).bencode()
        } catch (_: Exception) { return }
        val imported = try { importTorrent(serialized) } catch (_: Exception) { return }
        if (hashes(imported.info.infoHashes().swig()) != task.identity) return
        store.saveMetadata(task.record.id, imported.bytes)
        task.needsMetadataSave = false
    }

    private fun tick() {
        val now = System.nanoTime()
        if (now - lastStats >= 500_000_000L) { session.postSessionStats(); lastStats = now }
        for (task in tasks.values) {
            try { refresh(task, now) } catch (_: Exception) { fail(task, "Torrent status or storage unavailable") }
        }
        schedule()
        lock.notifyAll()
    }

    private fun refresh(task: Task, now: Long) {
        if (!task.handle.isValid) { fail(task, "Torrent is no longer active"); return }
        val status = task.handle.status(true)
        if (task.metadata == null && status.hasMetadata()) acceptMetadata(task)
        if (task.error != null) return
        if (status.errorCode().isError && !task.recheckRequested) { fail(task, "Torrent storage or transfer error"); return }
        if (task.recheckRequested && !task.checking) {
            task.recheckRequested = false
            task.checked = false
            task.checking = true
            setActive(task, false)
            prepareOfflineCheck(task)
            task.handle.forceRecheck()
            task.handle.setFlags(TorrentFlags.STOP_WHEN_READY, TorrentFlags.STOP_WHEN_READY)
            task.handle.resume()
            return
        }
        if (task.checking && status.state() !in checkStates) finishCheck(task)
        val downloaded = status.totalWantedDone().coerceAtLeast(0L).coerceAtMost(total(task))
        if (downloaded != task.downloads) task.lastAdvance = now
        task.downloads = downloaded
        task.uploads = maxOf(task.uploads, status.allTimeUpload())
        task.downRate = status.downloadPayloadRate().coerceAtLeast(0)
        task.upRate = status.uploadPayloadRate().coerceAtLeast(0)
        if (task.needsMetadataSave && now - task.lastSaveRequest > 20_000_000_000L) requestMetadataSave(task)
        if (task.checked && !task.checking && !task.complete && !task.completionFlush && allSelectedVerified(task, status)) {
            // Completion and readable storage are separate: wait for native disk release.
            setActive(task, false)
            task.completionFlush = true
            requestFlush(task)
        }
        if (task.active && task.metadata == null && now - task.lastAdvance > 90_000_000_000L) {
            fail(task, "METADATA_TIMEOUT")
        } else if (task.active && !task.complete && now - task.lastAdvance > 300_000_000_000L) {
            fail(task, "NO_PEERS")
        }
    }

    private fun schedule() {
        val allowed = policy.networkAllowed
        val ready = tasks.values.filter { !it.checking && !it.recheckRequested && it.error == null && !it.record.paused }
        val transfers = ready.filter { !it.complete && !it.completionFlush &&
            (it.metadata == null || it.record.files.isNotEmpty()) }
        for (task in transfers) task.lowSpace = task.metadata != null && store.usableSpace() < policy.minFreeBytes
        val candidates = transfers.filterNot { it.lowSpace }.sortedWith(
            compareByDescending<Task> {
                it.deadlineRefs.isNotEmpty() || it.lastRead != 0L && System.nanoTime() - it.lastRead < 2_000_000_000L
            }.thenByDescending { it.record.pinned },
        )
        val chosen = if (!allowed) emptyList() else if (candidates.isNotEmpty()) {
            val downloads = candidates.take(policy.maxActive)
            if (policy.uploadWhileDownloading && policy.seedAfterCompletion) {
                downloads + ready.filter { it.complete }.take(policy.maxActive - downloads.size)
            } else downloads
        } else if (policy.seedAfterCompletion) ready.filter { it.complete }.take(policy.maxActive) else emptyList()

        // libtorrent uses zero per-torrent maxUploads as *unlimited*. Its zero session
        // unchoke slots are truly zero, including optimistic unchokes. When simultaneous
        // upload is not allowed, seed only in idle slots after downloads have paused.
        val allowUpload = chosen.any { if (it.complete) policy.seedAfterCompletion else policy.uploadWhileDownloading }
        tasks.values.filter { it.active && it !in chosen }.forEach { setActive(it, false) }
        if (allowUpload != uploadEnabled) {
            if (!allowUpload) tasks.values.filter { it.active }.forEach { setActive(it, false) }
            session.applySettings(SettingsPack().setInteger(settings_pack.int_types.unchoke_slots_limit.swigValue(), if (allowUpload) 8 else 0))
            uploadEnabled = allowUpload
        }
        chosen.forEach { setActive(it, true) }
    }

    private fun setActive(task: Task, value: Boolean) {
        if (task.active == value) return
        if (value) { task.handle.resume(); task.lastAdvance = System.nanoTime() } else task.handle.pause()
        task.active = value
    }

    private fun requestFlush(task: Task) {
        if (task.flushInFlight) return
        task.flushInFlight = true
        task.handle.flushCache()
    }

    private fun allSelectedVerified(task: Task, status: TorrentStatus): Boolean {
        if (task.record.files.isEmpty() || !status.isFinished || status.totalWantedDone() != total(task)) return false
        val files = checkNotNull(task.metadata).files
        return task.record.files.all { index ->
            val file = files[index]
            val path = ownedChild(task.data, file.name)
            isRegularOwned(path) && path.length() == file.length
        }
    }

    private fun fail(task: Task, reason: String) {
        task.error = reason
        task.complete = false
        task.checking = false
        task.completionFlush = false
        task.flushInFlight = false
        task.handle.pause()
        task.active = false
        invalidateReads(task)
    }

    private fun selectedFile(task: Task, index: Int): TorrentFile {
        require(index in task.record.files) { "Torrent file is not selected" }
        return checkNotNull(task.metadata).files[index]
    }

    private fun get(id: String): Task {
        ensureOpen()
        return requireNotNull(tasks[id]) { "Torrent task not found" }
    }

    private fun checkAvailableId(id: String) {
        require(id !in tasks && tasks.size < 256) { "Torrent task ID unavailable" }
        store.checkId(id)
        require(!store.wasRemoved(id)) { "Torrent task ID unavailable" }
        require(!store.hasRemovalIntent(id)) { "Torrent task cleanup is pending" }
    }

    private fun rejectDuplicate(identity: Set<String>, except: Task? = null) {
        require(tasks.values.none { it !== except && it.identity.any(identity::contains) }) { "Torrent already exists" }
    }

    private fun total(task: Task): Long = task.metadata?.files?.sumOf { if (it.index in task.record.files) it.length else 0L } ?: 0L

    private fun snapshot(task: Task): TorrentSnapshot {
        val state = when {
            task.error != null -> "error"
            task.checking || task.recheckRequested || task.completionFlush -> "checking"
            task.complete -> "complete"
            task.record.paused -> "paused"
            task.metadata != null && task.record.files.isEmpty() -> "selecting"
            !policy.networkAllowed || task.lowSpace -> "blocked"
            !task.active -> "queued"
            task.metadata == null -> "metadata"
            else -> "downloading"
        }
        return TorrentSnapshot(task.record.id, task.metadata, task.record.files, state,
            task.downloads, total(task), if (task.active) task.downRate else 0,
            if (task.active) task.upRate else 0, task.uploads, task.record.pinned,
            task.error ?: if (task.lowSpace) "NO_SPACE" else null)
    }

    private fun ensureOpen() { check(!closed) { "Torrent engine is closed" } }

    private fun readPiece(task: Task, selection: Long, path: File, fileLength: Long, fileOffset: Long,
        pieceLength: Int, offset: Long, destination: ByteArray, destinationOffset: Int, byteCount: Int,
        context: PieceReadContext): Int {
        require(offset in 0..fileLength && byteCount > 0 && destinationOffset in 0..destination.size &&
            byteCount <= destination.size - destinationOffset)
        if (offset == fileLength) return -1
        val absolute = fileOffset + offset
        val piece = (absolute / pieceLength).toInt()
        val within = (absolute % pieceLength).toInt()
        val count = minOf(byteCount.toLong(), fileLength - offset, (pieceLength - within).toLong()).toInt()
        synchronized(lock) {
            context.checkActive()
            if (closed || tasks[task.record.id] !== task || task.selectedEpoch != selection) throw PieceReadCancelledException()
            task.lastRead = System.nanoTime()
            val readEpoch = task.readEpoch
            val window = arrayListOf(piece)
            val end = ((fileOffset + fileLength - 1) / pieceLength).toInt()
            if (policy.playbackPrefetch) {
                for (lookahead in 1..2) {
                    if (piece + lookahead <= end && lookahead.toLong() * pieceLength <= 1_048_576L) {
                        window += piece + lookahead
                    }
                }
            }
            if (offset == 0L && end > piece && end !in window) window += end
            val registered = ArrayList<Int>()
            try {
                for ((position, index) in window.withIndex()) {
                    if (task.handle.havePiece(index) || task.deadlineRefs.size >= 32 && index !in task.deadlineRefs) continue
                    val refs = task.deadlineRefs.getOrDefault(index, 0)
                    task.deadlineRefs[index] = refs + 1
                    registered += index
                    if (refs == 0 || position == 0) task.handle.setPieceDeadline(index, position * 150)
                }
                schedule()
                var requiredFlush = 0L
                while (true) {
                    context.checkActive()
                    if (closed || tasks[task.record.id] !== task || task.selectedEpoch != selection || task.readEpoch != readEpoch) {
                        throw PieceReadCancelledException()
                    }
                    if (task.error != null) throw IOException("Torrent data is not readable")
                    if (task.checked && !task.checking && task.handle.havePiece(piece)) {
                        if (task.complete) break
                        if (requiredFlush == 0L) {
                            // An already in-flight flush can predate this piece. Require the
                            // next flush issued after the native have-piece observation.
                            requiredFlush = task.flushGeneration + if (task.flushInFlight) 2 else 1
                            if (!task.flushInFlight) requestFlush(task)
                        }
                        if (task.flushGeneration >= requiredFlush) break
                        if (!task.flushInFlight) requestFlush(task)
                    }
                    if (task.record.paused && !task.checking && !task.handle.havePiece(piece)) {
                        throw IOException("The torrent is paused")
                    }
                    try { lock.wait(minOf(150L, context.remainingMillis().coerceAtLeast(1L))) }
                    catch (_: InterruptedException) { Thread.currentThread().interrupt(); throw PieceReadCancelledException() }
                }
                context.checkActive()
                val privatePath = ownedChild(task.data, path.relativeTo(task.data).invariantSeparatorsPath)
                if (!isRegularOwned(privatePath)) throw IOException("Verified torrent file is unavailable")
                RandomAccessFile(privatePath, "r").use { file ->
                    file.seek(offset)
                    file.readFully(destination, destinationOffset, count)
                }
                context.checkActive()
                return count
            } finally {
                if (!closed && tasks[task.record.id] === task && task.readEpoch == readEpoch) {
                    for (index in registered) {
                        val refs = task.deadlineRefs[index] ?: continue
                        if (refs > 1) task.deadlineRefs[index] = refs - 1 else {
                            task.deadlineRefs.remove(index)
                            task.handle.resetPieceDeadline(index)
                        }
                    }
                    schedule()
                }
            }
        }
    }

    private fun invalidateReads(task: Task) {
        task.readEpoch++
        task.lastRead = 0L
        if (task.deadlineRefs.isNotEmpty() && task.handle.isValid) task.handle.clearPieceDeadlines()
        task.deadlineRefs.clear()
        lock.notifyAll()
    }
}

private val checkStates = setOf(TorrentStatus.State.CHECKING_FILES, TorrentStatus.State.CHECKING_RESUME_DATA)

private fun requireSelection(metadata: TorrentMetadata, files: Set<Int>) {
    require(files.isNotEmpty() && files.all { index ->
        metadata.files.getOrNull(index)?.let { !it.pad && it.length > 0 } == true
    }) { "Invalid torrent file selection" }
}

private fun checkPrivatePaths(data: File, metadata: TorrentMetadata) {
    metadata.files.filterNot { it.pad }.forEach { file ->
        val path = ownedChild(data, file.name)
        require(!path.exists() || isRegularOwned(path)) { "Torrent data is not a regular file" }
    }
}

private fun filePriorities(metadata: TorrentMetadata, files: Set<Int>): Array<Priority> =
    Array(metadata.files.size) { if (it in files) Priority.DEFAULT else Priority.IGNORE }

private fun mediaType(name: String): String = when (name.substringAfterLast('.').lowercase()) {
    "mp4", "m4v" -> "video/mp4"
    "mkv" -> "video/x-matroska"
    "webm" -> "video/webm"
    "avi" -> "video/x-msvideo"
    "ts", "m2ts" -> "video/mp2t"
    "mp3" -> "audio/mpeg"
    "flac" -> "audio/flac"
    else -> "application/octet-stream"
}

private fun watchedAlerts() = listOf(AlertType.SESSION_STATS, AlertType.CACHE_FLUSHED,
    AlertType.TORRENT_CHECKED, AlertType.METADATA_RECEIVED, AlertType.SAVE_RESUME_DATA,
    AlertType.TORRENT_ERROR, AlertType.FILE_ERROR, AlertType.TORRENT_REMOVED)
