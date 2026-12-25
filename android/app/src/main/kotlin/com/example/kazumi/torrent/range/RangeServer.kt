package com.example.kazumi.torrent

import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.channels.CancelledKeyException
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.nio.channels.ServerSocketChannel
import java.nio.channels.SocketChannel
import java.security.SecureRandom
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

enum class RangeFailure { UPSTREAM_TIMEOUT, UPSTREAM_UNAVAILABLE }

class RangeLease internal constructor(
    val url: String,
    private val cancel: () -> Unit,
    private val revoke: () -> Unit,
) : Closeable {
    /** Cancel reads issued before an explicit player seek; keep the same URL. */
    fun cancelReads() = cancel()
    override fun close() = revoke()
}

/** A bounded, deliberately single-request HTTP/1.x bridge. Never opens paths. */
class RangeServer(
    private val readTimeoutMs: Long = 12_000,
    private val idleLeaseMs: Long = 10 * 60_000,
    private val maxConnections: Int = 12,
) : Closeable {
    init {
        require(readTimeoutMs in 1..300_000 && idleLeaseMs in 1..86_400_000)
        require(maxConnections in 1..64)
    }

    private val lock = Any()
    private val closed = AtomicBoolean()
    private val random = SecureRandom()
    private val sessions = ConcurrentHashMap<String, Session>()
    private val connections = ConcurrentHashMap.newKeySet<SocketChannel>()
    private val listener = ServerSocketChannel.open().apply {
        try {
            bind(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), 0), maxConnections)
        } catch (e: IOException) {
            closeQuietly(this)
            throw IOException("Cannot start local playback server", e)
        }
    }
    private val authority = "127.0.0.1:${(listener.localAddress as InetSocketAddress).port}"
    private val workers = ThreadPoolExecutor(
        0, maxConnections, 30, TimeUnit.SECONDS, SynchronousQueue(),
        { runnable -> Thread(runnable, "kazumi-range-worker").apply { isDaemon = true } },
    )
    private val expiry = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "kazumi-range-expiry").apply { isDaemon = true }
    }

    init {
        val sweepMs = idleLeaseMs.coerceIn(50, 30_000)
        expiry.scheduleWithFixedDelay({
            sessions.forEach { (token, session) ->
                if (session.expire()) sessions.remove(token, session)
            }
        }, sweepMs, sweepMs, TimeUnit.MILLISECONDS)
        Thread({ acceptConnections() }, "kazumi-range-accept").apply {
            isDaemon = true
            start()
        }
    }

    /** A lease exposes this specific file only. No title, path or task ID is in the URL. */
    fun open(source: PieceSource, onFailure: ((RangeFailure) -> Unit)? = null): RangeLease {
        val session = Session(source, idleLeaseMs, onFailure)
        val token = synchronized(lock) {
            check(!closed.get()) { "Playback server is closed" }
            check(sessions.size < MAX_LEASES) { "Too many playback leases" }
            generateSequence { newToken() }.first { sessions.putIfAbsent(it, session) == null }
        }
        return RangeLease("http://$authority/media/$token", session::cancelReads) {
            sessions.remove(token, session)
            session.revoke()
        }
    }

    override fun close() {
        synchronized(lock) {
            if (!closed.compareAndSet(false, true)) return
            closeQuietly(listener)
            sessions.values.forEach(Session::revoke)
            sessions.clear()
            connections.forEach(::closeQuietly)
            expiry.shutdownNow()
            workers.shutdownNow()
        }
    }

    private fun newToken(): String {
        val bytes = ByteArray(32).also(random::nextBytes)
        return buildString(64) {
            for (b in bytes) {
                append(HEX[(b.toInt() and 0xff) ushr 4])
                append(HEX[b.toInt() and 0xf])
            }
        }
    }

    private fun acceptConnections() {
        while (!closed.get()) {
            val channel = try {
                listener.accept()
            } catch (_: IOException) {
                close()
                return
            }
            synchronized(lock) {
                if (closed.get()) {
                    closeQuietly(channel)
                    return
                }
                connections.add(channel)
                try {
                    workers.execute {
                        try {
                            channel.use {
                                it.configureBlocking(false)
                                Selector.open().use { selector -> respond(Client(it, selector)) }
                            }
                        } catch (_: IOException) {
                            // Disconnects and send timeouts are ordinary player cancellation.
                        } catch (_: CancelledKeyException) {
                            // A lease can close its channel as the worker enters a selector wait.
                        } finally {
                            connections.remove(channel)
                        }
                    }
                } catch (_: RejectedExecutionException) {
                    connections.remove(channel)
                    closeQuietly(channel)
                }
            }
        }
    }

    private fun respond(client: Client) {
        val request = client.readRequest()
        if (request == null) {
            client.headers("400 Bad Request", 0)
            return
        }
        if (request.one("host") != authority || request.has("transfer-encoding") ||
            (request.has("content-length") && request.one("content-length") != "0") ||
            (request.has("origin") && request.one("origin") != "http://$authority") ||
            request.one("sec-fetch-site") == "cross-site"
        ) {
            client.headers("400 Bad Request", 0)
            return
        }
        val token = TOKEN.matchEntire(request.target)?.groupValues?.get(1)
        val session = token?.let(sessions::get)
        if (session == null || !session.attach(client.channel)) {
            client.headers("404 Not Found", 0)
            return
        }
        try {
            if (request.method != "GET" && request.method != "HEAD") {
                client.headers("405 Method Not Allowed", 0, "Allow" to "GET, HEAD")
                return
            }
            // RFC 9110 defines Range for GET only. HEAD returns GET metadata, no body.
            val partial = request.method == "GET" && request.has("range")
            val span = if (partial) parseRange(request.one("range"), session.length)
                else ByteSpan(0, session.length)
            if (span == null) {
                client.headers("416 Range Not Satisfiable", 0,
                    "Content-Range" to "bytes */${session.length}", "Accept-Ranges" to "bytes")
                return
            }
            val status = if (partial) "206 Partial Content" else "200 OK"
            val extra = mutableListOf("Content-Type" to session.contentType, "Accept-Ranges" to "bytes")
            if (partial) {
                extra += "Content-Range" to "bytes ${span.first}-${span.endExclusive - 1}/${session.length}"
            }
            val length = span.endExclusive - span.first
            if (request.method == "HEAD" || length == 0L) {
                client.headers(status, length, *extra.toTypedArray())
                return
            }
            var offset = span.first
            val buffer = ByteArray(CHUNK_SIZE)
            var committed = false
            while (offset < span.endExclusive) {
                val count = minOf(buffer.size.toLong(), span.endExclusive - offset).toInt()
                val context = PieceReadContext(deadline(readTimeoutMs), client::peerClosed)
                val read = try {
                    context.checkActive()
                    session.source.readAt(offset, buffer, 0, count, context).also {
                        context.checkActive()
                        if (it !in 1..count) throw IOException("Unexpected verified-read length")
                    }
                } catch (e: Exception) {
                    if (e is PieceReadCancelledException || context.cancelled) return
                    val reason = if (e is PieceTimeoutException || context.remainingMillis() == 0L)
                        RangeFailure.UPSTREAM_TIMEOUT else RangeFailure.UPSTREAM_UNAVAILABLE
                    // After a partial body was sent, closing produces a detectable short response.
                    session.notifyFailure(client.channel, reason)
                    if (!committed) client.headers("503 Service Unavailable", 0, "Retry-After" to "1")
                    return
                }
                if (!committed) {
                    client.headers(status, length, *extra.toTypedArray())
                    committed = true
                }
                client.write(ByteBuffer.wrap(buffer, 0, read))
                offset += read
            }
        } finally {
            session.detach(client.channel)
        }
    }

    private class Session(
        val source: PieceSource,
        idleMs: Long,
        private val onFailure: ((RangeFailure) -> Unit)?,
    ) {
        val length = source.length.also { require(it >= 0) }
        val contentType = source.contentType.takeIf(MEDIA_TYPE::matches) ?: "application/octet-stream"
        private val idleNanos = TimeUnit.MILLISECONDS.toNanos(idleMs)
        private var lastUsed = System.nanoTime()
        private var revoked = false
        private val active = mutableSetOf<SocketChannel>()

        @Synchronized fun attach(channel: SocketChannel): Boolean {
            if (revoked || expire()) return false
            lastUsed = System.nanoTime()
            return active.add(channel)
        }

        @Synchronized fun detach(channel: SocketChannel) {
            if (active.remove(channel)) lastUsed = System.nanoTime()
        }

        @Synchronized fun expire(): Boolean {
            if (!revoked && active.isEmpty() && System.nanoTime() - lastUsed >= idleNanos) revoked = true
            return revoked
        }

        @Synchronized fun cancelReads() {
            active.forEach(::closeQuietly)
            active.clear()
            lastUsed = System.nanoTime()
        }

        @Synchronized fun revoke() {
            revoked = true
            cancelReads()
        }

        fun notifyFailure(channel: SocketChannel, reason: RangeFailure) {
            if (synchronized(this) { !revoked && channel in active }) {
                // Callback cannot break transport or hold a cancellation lock.
                runCatching { onFailure?.invoke(reason) }
            }
        }
    }

    private data class Request(val method: String, val target: String, val headers: Map<String, List<String>>) {
        fun one(name: String) = headers[name]?.singleOrNull()
        fun has(name: String) = headers.containsKey(name)
    }

    private class Client(val channel: SocketChannel, private val selector: Selector) {
        private val key = channel.register(selector, 0)
        private val probe = ByteBuffer.allocate(1)

        fun readRequest(): Request? {
            val endAt = deadline(IO_TIMEOUT_MS)
            val buffer = ByteBuffer.allocate(MAX_HEADER_BYTES)
            var scanned = 0
            while (buffer.hasRemaining()) {
                val n = channel.read(buffer)
                if (n < 0) return null
                if (n == 0) {
                    await(SelectionKey.OP_READ, endAt)
                    continue
                }
                val bytes = buffer.array()
                while (scanned + 3 < buffer.position()) {
                    if (bytes[scanned] == 13.toByte() && bytes[scanned + 1] == 10.toByte() &&
                        bytes[scanned + 2] == 13.toByte() && bytes[scanned + 3] == 10.toByte()
                    ) {
                        if (scanned + 4 != buffer.position()) return null // No body or pipeline.
                        return parseRequest(String(bytes, 0, scanned, Charsets.ISO_8859_1))
                    }
                    scanned++
                }
                if (endAt - System.nanoTime() <= 0) throw SocketTimeoutException()
            }
            return null
        }

        fun peerClosed(): Boolean {
            if (!channel.isOpen) return true
            return try {
                probe.clear()
                // After request headers, further client input is not part of this exchange.
                channel.read(probe) != 0
            } catch (_: IOException) {
                true
            }
        }

        fun headers(status: String, length: Long, vararg extra: Pair<String, String>) {
            val bytes = buildString {
                append("HTTP/1.1 $status\r\nContent-Length: $length\r\n")
                append("Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n")
                for ((name, value) in extra) append("$name: $value\r\n")
                append("\r\n")
            }.toByteArray(Charsets.US_ASCII)
            write(ByteBuffer.wrap(bytes))
        }

        fun write(buffer: ByteBuffer) {
            val endAt = deadline(IO_TIMEOUT_MS)
            while (buffer.hasRemaining()) {
                if (channel.write(buffer) == 0) await(SelectionKey.OP_WRITE, endAt)
                if (endAt - System.nanoTime() <= 0) throw SocketTimeoutException()
            }
        }

        private fun await(op: Int, endAt: Long) {
            if (!channel.isOpen || Thread.currentThread().isInterrupted) throw PieceReadCancelledException()
            val remain = endAt - System.nanoTime()
            if (remain <= 0) throw SocketTimeoutException()
            key.interestOps(op)
            selector.select(minOf(250, TimeUnit.NANOSECONDS.toMillis(remain) + 1))
            selector.selectedKeys().clear()
        }
    }

    private data class ByteSpan(val first: Long, val endExclusive: Long)

    private companion object {
        const val HEX = "0123456789abcdef"
        const val MAX_LEASES = 64
        const val MAX_HEADER_BYTES = 8 * 1024
        const val CHUNK_SIZE = 64 * 1024
        const val IO_TIMEOUT_MS = 5_000L
        val TOKEN = Regex("/media/([0-9a-f]{64})")
        val MEDIA_TYPE = Regex("[A-Za-z0-9.+-]{1,64}/[A-Za-z0-9.+-]{1,64}")
        val HEADER_NAME = Regex("[!#$%&'*+.^_`|~A-Za-z0-9-]+")
        val REQUEST_LINE = Regex("""([A-Z]{1,12}) ([^\s]{1,512}) HTTP/1\.[01]""")
        val BYTE_RANGE = Regex("bytes=([0-9]*)-([0-9]*)", RegexOption.IGNORE_CASE)

        fun parseRequest(raw: String): Request? {
            val lines = raw.split("\r\n")
            if (lines.size > 64) return null
            val match = REQUEST_LINE.matchEntire(lines[0]) ?: return null
            val headers = mutableMapOf<String, MutableList<String>>()
            for (line in lines.drop(1)) {
                val separator = line.indexOf(':')
                if (separator <= 0) return null
                val name = line.substring(0, separator)
                if (!HEADER_NAME.matches(name)) return null
                val value = line.substring(separator + 1)
                if (value.any { it != '\t' && (it < ' ' || it == '\u007f') }) return null
                headers.getOrPut(name.lowercase(Locale.ROOT)) { mutableListOf() }.add(value.trim(' ', '\t'))
            }
            return Request(match.groupValues[1], match.groupValues[2], headers)
        }

        fun parseRange(raw: String?, length: Long): ByteSpan? {
            if (raw == null || length == 0L) return null
            val match = BYTE_RANGE.matchEntire(raw) ?: return null
            val (lower, upper) = match.destructured
            if (lower.isEmpty()) {
                if (upper.isEmpty()) return null
                val suffix = decimal(upper).coerceAtMost(length)
                return if (suffix == 0L) null else ByteSpan(length - suffix, length)
            }
            val first = decimal(lower)
            if (first >= length) return null
            val last = if (upper.isEmpty()) length - 1 else minOf(decimal(upper), length - 1)
            return if (last < first) null else ByteSpan(first, last + 1)
        }

        fun decimal(digits: String): Long = digits.trimStart('0').let {
            if (it.isEmpty()) 0 else it.toLongOrNull() ?: Long.MAX_VALUE
        }

        fun deadline(ms: Long) = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(ms)
        fun closeQuietly(closeable: Closeable) {
            try { closeable.close() } catch (_: IOException) { /* already closed */ }
        }
    }
}
