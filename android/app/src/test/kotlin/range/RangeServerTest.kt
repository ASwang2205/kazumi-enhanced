package com.example.kazumi.torrent

import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardOpenOption
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

object RangeServerTest {
    private data class Response(val code: Int, val length: Long, val range: String?, val body: String)

    @JvmStatic
    fun main(args: Array<String>) {
        semantics()
        cancellationsAndTimeout()
        truncatedBody()
        largeOffsets()
        println("RangeServerTest: HTTP, lease security, live cancellation, timeout and >2 GiB passed")
    }

    private fun exchange(url: String, method: String = "GET", range: String? = null): Response {
        val request = URI(url).toURL().openConnection() as HttpURLConnection
        try {
            request.connectTimeout = 3000
            request.readTimeout = 5000
            request.requestMethod = method
            if (range != null) request.setRequestProperty("Range", range)
            val code = request.responseCode
            val body = if (code < 400) request.inputStream.use { it.readBytes().decodeToString() } else ""
            return Response(code, request.contentLengthLong, request.getHeaderField("Content-Range"), body)
        } finally {
            request.disconnect()
        }
    }

    private fun socket(url: URI, headers: String, path: String = url.rawPath, method: String = "GET"): Socket =
        Socket().apply {
            soTimeout = 5000
            connect(InetSocketAddress(url.host, url.port), 3000)
            getOutputStream().write("$method $path HTTP/1.1\r\n$headers\r\n".toByteArray())
        }

    private fun raw(url: URI, headers: String, path: String = url.rawPath, method: String = "GET"): Int =
        socket(url, headers, path, method).use {
            it.getInputStream().bufferedReader().readLine().split(' ')[1].toInt()
        }

    private fun memory(text: String, onRead: () -> Unit = {}): PieceSource = object : PieceSource {
        private val data = text.toByteArray()
        override val length = data.size.toLong()
        override val contentType = "video/mp4"
        override fun readAt(offset: Long, destination: ByteArray, destinationOffset: Int, byteCount: Int, context: PieceReadContext): Int {
            context.checkActive()
            onRead()
            data.copyInto(destination, destinationOffset, offset.toInt(), offset.toInt() + byteCount)
            return byteCount
        }
    }

    private fun semantics() {
        val reads = AtomicInteger()
        RangeServer().use { server ->
            val lease = server.open(memory("0123456789") { reads.incrementAndGet() })
            val url = URI(lease.url)
            check(url.host == "127.0.0.1")
            check(exchange(lease.url, "HEAD", "bytes=2-5") == Response(200, 10, null, ""))
            check(reads.get() == 0) { "HEAD must not fetch pieces" }
            check(exchange(lease.url) == Response(200, 10, null, "0123456789"))
            check(exchange(lease.url, range = "bytes=2-5") == Response(206, 4, "bytes 2-5/10", "2345"))
            check(exchange(lease.url, range = "bytes=-3") == Response(206, 3, "bytes 7-9/10", "789"))
            check(exchange(lease.url, range = "bytes=6-") == Response(206, 4, "bytes 6-9/10", "6789"))
            check(exchange(lease.url, range = "bytes=3-999999999999999999999") == Response(206, 7, "bytes 3-9/10", "3456789"))
            for (range in listOf("bytes=-0", "bytes=10-", "bytes=4-2", "bytes=1-2,4-6", "bytes=+1-2", "items=1-2", "bytes=99999999999999999999-")) {
                check(exchange(lease.url, range = range) == Response(416, 0, "bytes */10", "")) { range }
            }
            val host = "Host: ${url.rawAuthority}\r\n"
            check(raw(url, host + "Range: bytes=1-2\r\nRange: bytes=3-4\r\n") == 416)
            check(raw(url, "Host: other.example\r\n") == 400)
            check(raw(url, host + "Origin: https://other.example\r\n") == 400)
            check(raw(url, host, path = "/media/" + "a".repeat(64)) == 404)
            check(raw(url, host, path = url.rawPath + "/other.mkv") == 404)
            check(raw(url, host, method = "POST") == 405)
            lease.close()
            check(exchange(lease.url).code == 404)
            server.open(memory("")).use { empty ->
                check(exchange(empty.url) == Response(200, 0, null, ""))
                check(exchange(empty.url, range = "bytes=-1") == Response(416, 0, "bytes */0", ""))
            }
        }
        RangeServer(idleLeaseMs = 50).use { server ->
            server.open(memory("unavailable after expiry")).use { lease ->
                Thread.sleep(120)
                check(exchange(lease.url).code == 404)
            }
        }
    }

    private fun cancellationsAndTimeout() {
        val entered = CountDownLatch(2)
        val cancelled = CountDownLatch(2)
        val failures = mutableListOf<RangeFailure>()
        val available = memory("abcdefg")
        val source = object : PieceSource {
            override val length = 7L
            override fun readAt(offset: Long, destination: ByteArray, destinationOffset: Int, byteCount: Int, context: PieceReadContext): Int {
                if (offset == 0L || offset == 2L) {
                    entered.countDown()
                    try {
                        while (true) {
                            context.checkActive()
                            Thread.sleep(5)
                        }
                    } catch (cancel: PieceReadCancelledException) {
                        cancelled.countDown()
                        throw cancel
                    }
                }
                return available.readAt(offset, destination, destinationOffset, byteCount, context)
            }
        }
        RangeServer(readTimeoutMs = 1200).use { server ->
            server.open(source) { synchronized(failures) { failures.add(it) } }.use { lease ->
                val url = URI(lease.url)
                val hdr = "Host: ${url.rawAuthority}\r\n"
                socket(url, hdr + "Range: bytes=0-1\r\n").use { abandoned ->
                    socket(url, hdr + "Range: bytes=2-3\r\n").use { explicit ->
                        check(entered.await(700, TimeUnit.MILLISECONDS))
                        check(exchange(lease.url, range = "bytes=6-").body == "g")
                        abandoned.close()
                        // Only the disconnected request is cancelled; the other request stays open.
                        val disconnectedBy = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(400)
                        while (cancelled.count == 2L && System.nanoTime() < disconnectedBy) Thread.sleep(5)
                        check(cancelled.count == 1L)
                        lease.cancelReads()
                        check(cancelled.await(500, TimeUnit.MILLISECONDS))
                        check(explicit.getInputStream().read() == -1)
                    }
                }
                repeat(10) { i ->
                    val index = listOf(5, 3, 6, 4)[i % 4]
                    check(exchange(lease.url, range = "bytes=$index-$index").body == "abcdefg"[index].toString())
                }
                synchronized(failures) { check(failures.isEmpty()) }
                check(exchange(lease.url, range = "bytes=0-1").code == 503)
                synchronized(failures) { check(failures == listOf(RangeFailure.UPSTREAM_TIMEOUT)) }
            }
        }
    }

    private fun truncatedBody() {
        val failure = CountDownLatch(1)
        val source = object : PieceSource {
            override val length = 6L
            override fun readAt(offset: Long, destination: ByteArray, destinationOffset: Int, byteCount: Int, context: PieceReadContext): Int {
                if (offset > 0) throw IOException("Unavailable test bytes")
                "AB".toByteArray().copyInto(destination, destinationOffset)
                return 2
            }
        }
        RangeServer().use { server ->
            server.open(source) { if (it == RangeFailure.UPSTREAM_UNAVAILABLE) failure.countDown() }.use { lease ->
                val url = URI(lease.url)
                socket(url, "Host: ${url.rawAuthority}\r\nRange: bytes=0-5\r\n").use { client ->
                    val response = client.getInputStream().readBytes().decodeToString()
                    check(response.startsWith("HTTP/1.1 206"))
                    check("Content-Length: 6\r\n" in response)
                    check(response.substringAfter("\r\n\r\n") == "AB")
                }
                check(failure.await(1, TimeUnit.SECONDS))
            }
        }
    }

    private fun largeOffsets() {
        val root = Files.createDirectories(java.nio.file.Paths.get("build", "range", "fixtures"))
        val file = Files.createTempFile(root, "large-", ".sparse")
        // Mark as sparse before writing high offsets: NTFS does not do it automatically.
        try {
            if (System.getProperty("os.name").startsWith("Windows")) {
                val fsutil = ProcessBuilder("fsutil", "sparse", "setflag", file.toString()).redirectErrorStream(true).start()
                fsutil.inputStream.use { it.readBytes() }
                check(fsutil.waitFor() == 0) { "Could not create sparse test fixture" }
            }
            val offset = 2_147_483_736L
            RandomAccessFile(file.toFile(), "rw").use { raf ->
                raf.seek(offset)
                raf.write("TAIL".toByteArray())
            }
            FileChannel.open(file, StandardOpenOption.READ).use { fd ->
                val source = object : PieceSource {
                    override val length = fd.size()
                    override fun readAt(offset: Long, destination: ByteArray, destinationOffset: Int, byteCount: Int, context: PieceReadContext): Int {
                        context.checkActive()
                        return fd.read(ByteBuffer.wrap(destination, destinationOffset, byteCount), offset)
                    }
                }
                RangeServer().use { server ->
                    server.open(source).use { lease ->
                        check(exchange(lease.url, "HEAD").length == 2_147_483_740L)
                        val expected = Response(206, 4, "bytes 2147483736-2147483739/2147483740", "TAIL")
                        check(exchange(lease.url, range = "bytes=2147483736-2147483739") == expected)
                        check(exchange(lease.url, range = "bytes=-4") == expected)
                    }
                }
            }
        } finally {
            Files.deleteIfExists(file)
        }
    }
}
