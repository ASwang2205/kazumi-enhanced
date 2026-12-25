package com.example.kazumi.torrent

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.FileVisitResult
import java.nio.file.SimpleFileVisitor
import java.nio.file.attribute.BasicFileAttributes
import org.libtorrent4j.SettingsPack
import org.libtorrent4j.swig.address
import org.libtorrent4j.swig.error_code
import org.libtorrent4j.swig.ip_filter
import org.libtorrent4j.swig.settings_pack

internal data class TorrentTaskRecord(
    val id: String,
    val magnet: String?,
    val trackers: List<String>,
    var files: Set<Int> = emptySet(),
    var pinned: Boolean = false,
    var paused: Boolean = false,
)

/** Durable intent and metainfo, never cached HAVE bits: restart hashes disk contents again. */
internal class TorrentTaskStore(directory: File) {
    private val root = ensureOwnedDirectory(directory).canonicalFile
    private val tasks = ensureOwnedDirectory(ownedChild(root, "tasks"))

    fun checkId(id: String) { require(id.matches(Regex("[A-Za-z0-9_-]{1,96}"))) { "Invalid torrent task ID" } }
    private fun dir(id: String): File { checkId(id); return ownedChild(tasks, id) }
    fun data(id: String): File = ensureOwnedDirectory(ownedChild(ensureOwnedDirectory(dir(id)), "data"))
    fun usableSpace(): Long = tasks.usableSpace

    fun load(): List<TorrentTaskRecord> = tasks.listFiles().orEmpty().sortedBy { it.name }.asSequence().mapNotNull { entry ->
        try {
            val file = ownedChild(dir(entry.name), "task.v1")
            if (!isRegularOwned(file) || file.length() > 100_000L) return@mapNotNull null
            DataInputStream(file.inputStream().buffered()).use { input ->
                require(input.readInt() == 1)
                val magnet = if (input.readBoolean()) input.readUTF() else null
                val trackerCount = input.readInt()
                require(trackerCount in 0..32)
                val trackers = List(trackerCount) { input.readUTF() }.mapNotNull(::safeTracker)
                val flags = input.readUnsignedByte()
                val fileCount = input.readInt()
                require(fileCount in 0..MAX_TORRENT_FILES)
                val files = List(fileCount) { input.readInt() }.toSet()
                require(files.size == fileCount && files.all { it in 0 until MAX_TORRENT_FILES } && input.read() == -1)
                TorrentTaskRecord(entry.name, magnet, trackers, files, flags and 1 != 0, flags and 2 != 0)
            }
        } catch (_: Exception) { null }
    }.take(256).toList()

    fun metadata(id: String): ByteArray? {
        val file = ownedChild(dir(id), "metadata.torrent")
        return if (isRegularOwned(file) && file.length() in 1L..MAX_TORRENT_BYTES.toLong()) file.readBytes() else null
    }

    fun saveMetadata(id: String, bytes: ByteArray) = atomic(id, "metadata.torrent") { it.write(bytes) }

    fun save(task: TorrentTaskRecord) = atomic(task.id, "task.v1") { stream ->
        val output = DataOutputStream(stream)
        output.writeInt(1)
        output.writeBoolean(task.magnet != null)
        task.magnet?.let(output::writeUTF)
        output.writeInt(task.trackers.size)
        task.trackers.forEach(output::writeUTF)
        output.writeByte((if (task.pinned) 1 else 0) or (if (task.paused) 2 else 0))
        output.writeInt(task.files.size)
        task.files.sorted().forEach(output::writeInt)
        output.flush()
    }

    fun forget(id: String) {
        val directory = dir(id)
        Files.deleteIfExists(ownedChild(directory, "task.v1").toPath())
        Files.deleteIfExists(ownedChild(directory, "metadata.torrent").toPath())
    }

    fun hasRemovalIntent(id: String): Boolean =
        isRegularOwned(ownedChild(dir(id), "delete.v1"))

    fun wasRemoved(id: String): Boolean =
        isRegularOwned(ownedChild(dir(id), "removed.v1"))

    fun markRemoval(id: String, deleteData: Boolean) = atomic(id, "delete.v1") {
        it.write(if (deleteData) 1 else 0)
    }

    fun pendingRemovals(): List<String> = tasks.list().orEmpty().filter { id ->
        try { hasRemovalIntent(id) } catch (_: Exception) { false }
    }

    /** Call only after native acknowledges that no disk activity remains, or before attaching. */
    fun finishRemoval(id: String) {
        val directory = dir(id)
        val marker = ownedChild(directory, "delete.v1").toPath()
        val mode = Files.newInputStream(marker, LinkOption.NOFOLLOW_LINKS).use {
            it.read().also { mode -> require(mode in 0..1 && it.read() == -1) }
        }
        if (mode == 1) {
            val data = ownedChild(directory, "data").toPath()
            if (Files.exists(data, LinkOption.NOFOLLOW_LINKS)) Files.walkFileTree(data, object : SimpleFileVisitor<Path>() {
                override fun visitFile(file: Path, attributes: BasicFileAttributes): FileVisitResult {
                    Files.delete(file)
                    return FileVisitResult.CONTINUE
                }
                override fun postVisitDirectory(dir: Path, error: IOException?): FileVisitResult {
                    if (error != null) throw error
                    Files.delete(dir)
                    return FileVisitResult.CONTINUE
                }
            })
        }
        forget(id)
        atomic(id, "removed.v1") { it.write(1) }
        Files.delete(marker)
    }

    private fun atomic(id: String, name: String, write: (FileOutputStream) -> Unit) {
        val directory = ensureOwnedDirectory(dir(id))
        val target = ownedChild(directory, name).toPath()
        val temporary = Files.createTempFile(directory.toPath(), "write-", ".tmp")
        try {
            FileOutputStream(temporary.toFile()).use { stream -> write(stream); stream.fd.sync() }
            try {
                Files.move(temporary, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            } catch (_: AtomicMoveNotSupportedException) {
                throw IOException("Torrent task storage does not support atomic replace")
            }
        } finally { Files.deleteIfExists(temporary) }
    }
}

internal fun torrentSessionSettings(test: Boolean, port: Int) = networkSettings(TorrentPolicy(), test, port).apply {
    stopTrackerTimeout(0)
    connectionsLimit(96)
    maxPeerlistSize(400)
    maxQueuedDiskBytes(8 * 1024 * 1024)
    setMaxMetadataSize(MAX_TORRENT_BYTES)
    setInteger(settings_pack.int_types.max_piece_count.swigValue(), MAX_TORRENT_PIECES)
    setInteger(settings_pack.int_types.metadata_token_limit.swigValue(), 100_000)
    setInteger(settings_pack.int_types.unchoke_slots_limit.swigValue(), 0)
    setInteger(settings_pack.int_types.allowed_fast_set_size.swigValue(), 0)
    setInteger(settings_pack.int_types.choking_algorithm.swigValue(), settings_pack.choking_algorithm_t.fixed_slots_choker.swigValue())
    setBoolean(settings_pack.bool_types.enable_lsd.swigValue(), false)
    setBoolean(settings_pack.bool_types.enable_upnp.swigValue(), false)
    setBoolean(settings_pack.bool_types.enable_natpmp.swigValue(), false)
    setBoolean(settings_pack.bool_types.enable_ip_notifier.swigValue(), false)
    setBoolean(settings_pack.bool_types.incoming_starts_queued_torrents.swigValue(), false)
    setBoolean(settings_pack.bool_types.disable_hash_checks.swigValue(), false)
    setBoolean(settings_pack.bool_types.ssrf_mitigation.swigValue(), true)
    setBoolean(settings_pack.bool_types.apply_ip_filter_to_trackers.swigValue(), true)
    setBoolean(settings_pack.bool_types.validate_https_trackers.swigValue(), true)
    setBoolean(settings_pack.bool_types.rate_limit_ip_overhead.swigValue(), true)
    setBoolean(settings_pack.bool_types.allow_multiple_connections_per_ip.swigValue(), test)
    setBoolean(settings_pack.bool_types.no_connect_privileged_ports.swigValue(), true)
    setBoolean(settings_pack.bool_types.ban_web_seeds.swigValue(), true)
    if (test) setDhtBootstrapNodes("")
}

internal fun networkSettings(policy: TorrentPolicy, test: Boolean, port: Int) = SettingsPack().apply {
    val online = policy.networkAllowed
    uploadRateLimit(policy.uploadLimitBytes)
    downloadRateLimit(policy.downloadLimitBytes)
    setEnableDht(online && !test)
    setBoolean(settings_pack.bool_types.enable_incoming_tcp.swigValue(), online && test)
    setBoolean(settings_pack.bool_types.enable_outgoing_tcp.swigValue(), online)
    setBoolean(settings_pack.bool_types.enable_incoming_utp.swigValue(), false)
    setBoolean(settings_pack.bool_types.enable_outgoing_utp.swigValue(), online && !test)
    listenInterfaces(if (!online) "" else if (test) "127.0.0.1:$port" else "0.0.0.0:0,[::]:0")
}

internal fun torrentIpFilter(test: Boolean): ip_filter = ip_filter().apply {
    fun rule(first: String, last: String, blocked: Boolean = true) {
        val error = error_code()
        val start = address.from_string(first, error)
        check(!error.failed())
        val end = address.from_string(last, error)
        check(!error.failed())
        add_rule(start, end, if (blocked) 1L else 0L)
    }
    if (test) {
        rule("0.0.0.0", "255.255.255.255")
        rule("::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")
        rule("127.0.0.1", "127.0.0.1", false)
    } else {
        rule("0.0.0.0", "0.255.255.255")
        rule("10.0.0.0", "10.255.255.255")
        rule("100.64.0.0", "100.127.255.255")
        rule("127.0.0.0", "127.255.255.255")
        rule("169.254.0.0", "169.254.255.255")
        rule("172.16.0.0", "172.31.255.255")
        rule("192.0.0.0", "192.0.0.255")
        rule("192.168.0.0", "192.168.255.255")
        rule("198.18.0.0", "198.19.255.255")
        rule("224.0.0.0", "255.255.255.255")
        rule("::", "1fff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")
        rule("4000::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")
        rule("2001:db8::", "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff")
        rule("2002::", "2002:ffff:ffff:ffff:ffff:ffff:ffff:ffff")
    }
}

/** LibTorrent default LAN peers bypass global caps and are never choked; use global for all. */
internal fun torrentPeerClasses(): ip_filter = ip_filter().apply {
    val error = error_code()
    // libtorrent session::global_peer_class_id is 0; masks have one bit per class.
    add_rule(address.from_string("0.0.0.0", error), address.from_string("255.255.255.255", error), 1L)
    check(!error.failed())
    add_rule(address.from_string("::", error), address.from_string("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", error), 1L)
    check(!error.failed())
}
