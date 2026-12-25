package com.example.kazumi.torrent

import java.io.ByteArrayOutputStream
import java.io.File
import java.net.URI
import java.net.URLDecoder
import java.nio.file.Files
import java.nio.file.LinkOption
import java.text.Normalizer
import java.util.Locale
import org.libtorrent4j.AddTorrentParams
import org.libtorrent4j.TorrentInfo
import org.libtorrent4j.Vectors
import org.libtorrent4j.swig.add_torrent_params
import org.libtorrent4j.swig.error_code
import org.libtorrent4j.swig.file_flags_t
import org.libtorrent4j.swig.info_hash_t
import org.libtorrent4j.swig.load_torrent_limits

data class TorrentFile(val index: Int, val name: String, val length: Long, val pad: Boolean)
data class TorrentMetadata(val name: String, val infoHash: String, val files: List<TorrentFile>)

internal const val MAX_TORRENT_BYTES = 8 * 1024 * 1024
internal const val MAX_TORRENT_PIECE = 16 * 1024 * 1024
internal const val MAX_TORRENT_FILES = 4096
internal const val MAX_TORRENT_PIECES = 400_000

internal data class ImportedTorrent(val bytes: ByteArray, val params: AddTorrentParams,
    val info: TorrentInfo, val metadata: TorrentMetadata, val trackers: List<String>)

internal data class ImportedMagnet(val locator: String, val params: AddTorrentParams,
    val hashes: Set<String>, val trackers: List<String>)

internal fun hashes(value: info_hash_t): Set<String> = buildSet {
    if (value.has_v1()) add(value.getV1().to_hex())
    if (value.has_v2()) add(value.getV2().to_hex())
}

internal fun readMetadata(info: TorrentInfo): TorrentMetadata {
    require(info.isValid && !info.isI2p) { "Unsupported torrent metadata" }
    require(info.pieceLength() in 1..MAX_TORRENT_PIECE && info.numPieces() in 1..MAX_TORRENT_PIECES)
    require(info.numFiles() in 1..MAX_TORRENT_FILES)
    val storage = info.files()
    val names = HashSet<String>()
    val directories = HashMap<String, String>()
    val files = List(info.numFiles()) { index ->
        require(!storage.fileAbsolutePath(index)) { "Torrent contains an absolute file path" }
        val flags: file_flags_t = storage.fileFlags(index)
        require(flags.and_(org.libtorrent4j.FileStorage.FLAG_SYMLINK).to_int() == 0) {
            "Torrent contains a symbolic link"
        }
        val path = storage.filePath(index).replace('\\', '/')
        val parts = path.split('/')
        require(path.length <= 1024 && parts.all(::validComponent)) { "Torrent contains an unsafe file path" }
        val normalized = parts.map { Normalizer.normalize(it, Normalizer.Form.NFC).lowercase(Locale.ROOT) }
        val key = normalized.joinToString("/")
        val pad = storage.padFileAt(index)
        if (!pad) {
            require(names.add(key) && key !in directories) { "Torrent contains conflicting file paths" }
            for (i in 1 until parts.size) {
                val prefix = normalized.take(i).joinToString("/")
                val actual = parts.take(i).joinToString("/")
                require(prefix !in names && directories.putIfAbsent(prefix, actual).let { it == null || it == actual }) {
                    "Torrent contains conflicting file paths"
                }
            }
        }
        val size = storage.fileSize(index)
        val start = storage.fileOffset(index)
        require(size >= 0 && start >= 0 && size <= info.totalSize() - start)
        TorrentFile(index, path, size, pad)
    }
    require(files.any { !it.pad && it.length > 0 })
    return TorrentMetadata(info.name(), hashes(info.infoHashes().swig()).first(), files)
}

private val reservedName = Regex("(?i)(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])")
private fun validComponent(value: String): Boolean = value.isNotEmpty() && value.length <= 255 &&
    value != "." && value != ".." && !value.endsWith('.') && !value.endsWith(' ') &&
    !reservedName.matches(value.substringBefore('.')) && value.none {
        it.code < 32 || it.code in 127..159 || it in "<>:/\\|?*" || it.code == 34 ||
            it.code == 0xfffd || it.code in 0x202a..0x202e || it.code in 0x2066..0x2069
    }

internal fun ownedChild(parent: File, relative: String): File {
    var child = parent
    for (part in relative.split('/')) {
        require(validComponent(part)) { "Invalid private torrent path" }
        val previous = child
        child = File(previous, part)
        require(!Files.isSymbolicLink(child.toPath()) && child.canonicalFile.parentFile == previous.canonicalFile) {
            "Unsafe private torrent path"
        }
    }
    return child
}

internal fun ensureOwnedDirectory(file: File): File {
    require(!Files.isSymbolicLink(file.toPath()) && (file.isDirectory || file.mkdirs())) {
        "Could not open the private torrent directory"
    }
    return file
}

internal fun isRegularOwned(file: File): Boolean = Files.isRegularFile(file.toPath(), LinkOption.NOFOLLOW_LINKS)

internal fun importTorrent(bytes: ByteArray): ImportedTorrent {
    require(bytes.size in 1..MAX_TORRENT_BYTES) { "Invalid torrent metadata size" }
    val root = Bencode(bytes).topDictionary()
    val infoNode = requireNotNull(root.children["info"]) { "Missing torrent info dictionary" }
    require(infoNode.kind == 'd' && "ssl-cert" !in infoNode.children) { "Unsupported torrent metadata" }
    validateRawPaths(infoNode)
    val trackers = buildList {
        val tiers = root.children["announce-list"]?.list.orEmpty()
        for (tier in tiers.take(32)) for (entry in tier.list.take(16)) {
            safeTracker(entry.text)?.let(::add)
        }
        safeTracker(root.children["announce"]?.text)?.let(::add)
    }.distinct().take(32)
    // Preserve the exact info dictionary and BEP 52 piece layers. Do not hand the native
    // library any web seeds, bootstrap addresses, explicit peers or app-unknown fields.
    val sanitized = ByteArrayOutputStream(bytes.size).apply {
        write('d'.code)
        write("4:info".toByteArray(Charsets.US_ASCII))
        write(bytes, infoNode.start, infoNode.end - infoNode.start)
        root.children["piece layers"]?.let { layers ->
            require(layers.kind == 'd')
            write("12:piece layers".toByteArray(Charsets.US_ASCII))
            write(bytes, layers.start, layers.end - layers.start)
        }
        write('e'.code)
    }.toByteArray()
    val error = error_code()
    val limits = load_torrent_limits().apply {
        setMax_buffer_size(MAX_TORRENT_BYTES)
        setMax_pieces(MAX_TORRENT_PIECES)
        setMax_decode_depth(64)
        setMax_decode_tokens(100_000)
    }
    val params = AddTorrentParams(add_torrent_params.load_torrent_buffer(Vectors.bytes2byte_vector(sanitized), error, limits))
    require(!error.failed()) { "Invalid torrent metadata" }
    val info = requireNotNull(params.torrentInfo) { "Invalid torrent metadata" }
    return ImportedTorrent(sanitized, params, info, readMetadata(info), trackers)
}

internal fun importMagnet(value: String): ImportedMagnet {
    require(value.length in 1..16_384 && value.startsWith("magnet:?", ignoreCase = true)) { "Invalid magnet" }
    val tokens = value.substring(8).split('&')
    require(tokens.size <= 128) { "Magnet contains too many fields" }
    val ids = mutableListOf<String>()
    val trackers = mutableListOf<String>()
    for (token in tokens) {
        if ('=' !in token) continue
        val key = URLDecoder.decode(token.substringBefore('='), "UTF-8")
        if (key != "xt" && key != "tr") continue
        val data = URLDecoder.decode(token.substringAfter('='), "UTF-8")
        if (key == "xt" && Regex("(?i)urn:(btih:([0-9a-f]{40}|[a-z2-7]{32})|btmh:1220[0-9a-f]{64})").matches(data)) {
            ids += data.lowercase(Locale.ROOT)
        } else if (key == "tr") safeTracker(data)?.let(trackers::add)
    }
    val uniqueIds = ids.distinct()
    require(uniqueIds.isNotEmpty() && uniqueIds.size <= 2 &&
        uniqueIds.map { it.substringBeforeLast(':') }.distinct().size == uniqueIds.size) { "Invalid magnet hashes" }
    val clean = "magnet:?" + uniqueIds.joinToString("&") { "xt=$it" }
    val params = AddTorrentParams.parseMagnetUri(clean)
    val supported = hashes(params.infoHashes.swig())
    require(supported.isNotEmpty()) { "Unsupported magnet hashes" }
    return ImportedMagnet(clean, params, supported, trackers.distinct().take(32))
}

internal fun safeTracker(value: String?): String? {
    if (value.isNullOrEmpty() || value.length > 2048 || value.any { it.code <= 32 || it.code >= 127 }) return null
    val uri = try { URI(value) } catch (_: Exception) { return null }
    val scheme = uri.scheme?.lowercase(Locale.ROOT)
    val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.') ?: return null
    if (scheme !in setOf("https", "http", "udp") || uri.userInfo != null || uri.fragment != null ||
        uri.port !in -1..65535 || uri.port == 0 || (scheme == "udp" && uri.port < 1024) ||
        host.length > 253 || !host.contains('.') || host.lastOrNull()?.isDigit() != false ||
        host.endsWith(".local") || host.endsWith(".localhost") || host.endsWith(".internal") ||
        host.endsWith(".home.arpa") || host.endsWith(".onion") || host.endsWith(".i2p")) return null
    return value
}

private fun validateRawPaths(info: Node) {
    fun component(node: Node?) {
        require(node?.kind == ':' && node.text?.let(::validComponent) == true) { "Torrent contains an unsafe file path" }
    }
    component(info.children["name"])
    info.children["name.utf-8"]?.let(::component)
    fun attributes(node: Node) {
        require("symlink path" !in node.children && node.children["attr"]?.text?.contains('l') != true) {
            "Torrent contains a symbolic link"
        }
    }
    attributes(info)
    info.children["files"]?.let { files ->
        require(files.kind == 'l' && files.list.size in 1..MAX_TORRENT_FILES)
        for (file in files.list) {
            attributes(file)
            for (key in listOf("path", "path.utf-8")) {
                if (key == "path.utf-8" && key !in file.children) continue
                val path = file.children[key]
                require(path?.kind == 'l' && path.list.isNotEmpty())
                path.list.forEach(::component)
            }
        }
    }
    fun tree(dir: Node) {
        require(dir.kind == 'd')
        for ((key, node) in dir.children) {
            if (key.isEmpty()) attributes(node) else {
                require(validComponent(key)) { "Torrent contains an unsafe file path" }
                tree(node)
            }
        }
    }
    info.children["file tree"]?.let(::tree)
}

private data class Node(val start: Int, val end: Int, val kind: Char,
    val text: String? = null, val children: Map<String, Node> = emptyMap(), val list: List<Node> = emptyList())

/** Bounded shape validation; libtorrent remains authoritative for torrent semantics and hashes. */
private class Bencode(private val bytes: ByteArray) {
    private var pos = 0
    private var tokens = 0
    fun topDictionary(): Node = node(0).also { require(it.kind == 'd' && pos == bytes.size) { "Invalid torrent bencode" } }
    private fun peek(): Char = bytes.getOrNull(pos)?.toInt()?.and(255)?.toChar() ?: throw IllegalArgumentException("Truncated torrent metadata")
    private fun node(depth: Int): Node {
        require(depth < 64 && ++tokens <= 100_000) { "Torrent metadata is too complex" }
        val start = pos
        return when (val tag = peek()) {
            'i' -> {
                pos++
                val n = pos
                while (peek() != 'e') { pos++; require(pos - n <= 20) }
                val number = String(bytes, n, pos - n, Charsets.US_ASCII)
                require(number.toLongOrNull()?.toString() == number)
                pos++
                Node(start, pos, tag)
            }
            'l' -> {
                pos++
                val values = ArrayList<Node>()
                while (peek() != 'e') values += node(depth + 1)
                pos++
                Node(start, pos, tag, list = values)
            }
            'd' -> {
                pos++
                val values = LinkedHashMap<String, Node>()
                // Dictionary keys may be binary (BEP 52 piece layers); Latin-1 preserves uniqueness.
                while (peek() != 'e') {
                    val key = string(depth + 1, true).text ?: throw IllegalArgumentException("Torrent key is too large")
                    require(key !in values) { "Duplicate torrent key" }
                    values[key] = node(depth + 1)
                }
                pos++
                val decoded = LinkedHashMap<String, Node>()
                for ((key, child) in values) {
                    val data = key.toByteArray(Charsets.ISO_8859_1)
                    val utf8 = data.toString(Charsets.UTF_8)
                    val name = if (utf8.toByteArray(Charsets.UTF_8).contentEquals(data)) utf8 else key
                    require(decoded.put(name, child) == null) { "Conflicting torrent key" }
                }
                Node(start, pos, tag, children = decoded)
            }
            in '0'..'9' -> string(depth, false)
            else -> throw IllegalArgumentException("Invalid torrent bencode")
        }
    }
    private fun string(depth: Int, key: Boolean): Node {
        require(depth < 64 && ++tokens <= 100_000)
        val start = pos
        val first = peek()
        require(first in '0'..'9')
        var size = 0
        while (peek() in '0'..'9') {
            require(pos == start || first != '0')
            val digit = peek() - '0'
            require(size <= (bytes.size - digit) / 10)
            size = size * 10 + digit
            pos++
        }
        require(peek() == ':' && size <= bytes.size - pos - 1)
        pos++
        val value = if (size <= 4096) String(bytes, pos, size, if (key) Charsets.ISO_8859_1 else Charsets.UTF_8) else null
        pos += size
        return Node(start, pos, ':', text = value)
    }
}
