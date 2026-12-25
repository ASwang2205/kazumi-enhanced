package com.example.kazumi.torrent

import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/** Actual local peers, verified native PieceSource, and two independent media containers. */
object NativePlaybackTest {
    private const val PIECE = 64 * 1024

    @JvmStatic
    fun main(args: Array<String>) {
        require(args.size == 1 || args.size == 3)
        val work = File("build/range/fixtures").apply { mkdirs() }.toPath()
        val run = Files.createTempDirectory(work, "native-").toFile()
        try {
            for (extension in listOf("mp4", "mkv")) {
                verifyPlayback(File(run, extension).apply { mkdirs() }, extension, args)
            }
        } finally {
            run.deleteRecursively()
        }
    }

    private fun verifyPlayback(root: File, extension: String, args: Array<String>) {
        val ffmpeg = args[0]
        val sRoot = File(root, "seed")
        val lRoot = File(root, "leecher")
        val media = File(sRoot, "tasks/seed/data/fixture.$extension")
        check(media.parentFile.mkdirs())
        // No audio track. Default MP4 output writes moov after mdat (no +faststart).
        runProcess(
            root, 90, ffmpeg, "-hide_banner", "-loglevel", "error", "-f", "lavfi",
            "-i", "testsrc2=size=640x360:rate=24", "-t", "24", "-an", "-c:v", "libx264",
            "-pix_fmt", "yuv420p", "-preset", "ultrafast", "-crf", "7", "-g", "24",
            "-keyint_min", "24", "-sc_threshold", "0", media.absolutePath,
        )
        val all = media.readBytes()
        check(all.size > 3 * 1024 * 1024) { "Generated fixture too small to show partial playback" }
        if (extension == "mp4") {
            check("moov" in all.copyOfRange(all.size - PIECE, all.size).toString(Charsets.ISO_8859_1))
        }
        val torrent = torrentFor(media.name, all)
        val headHash = frameHash(root, ffmpeg, media.absolutePath, "0.5")
        check(NativeTorrentEngine.inspectTorrent(torrent).files.single().length == all.size.toLong())
        val offlinePolicy = TorrentPolicy(
            networkAllowed = true, uploadWhileDownloading = true, seedAfterCompletion = true, minFreeBytes = 0,
            uploadLimitBytes = 2 * 1024 * 1024,
        )
        NativeTorrentEngine(sRoot, offlineTest = true).use { seed ->
            NativeTorrentEngine(lRoot, offlineTest = true).use { client ->
                seed.applyPolicy(offlinePolicy)
                client.applyPolicy(offlinePolicy.copy(downloadLimitBytes = 512 * 1024))
                seed.addTorrent("seed", torrent, setOf(0))
                waitFor("seed hash check", 20) { seed.snapshots().any { it.id == "seed" && it.state == "complete" } }
                client.addTorrent("stream", torrent, setOf(0))
                val port = seed.testListenPort()
                check(port in 1..65535)
                client.connectTestPeer("stream", "127.0.0.1", port)
                RangeServer(readTimeoutMs = 25_000).use { server ->
                    server.open(client.pieceSource("stream", 0)).use { lease ->
                        // Range maps to the first and last verified pieces over real BT.
                        check(requestRange(lease.url, "bytes=0-31").contentEquals(all.copyOf(32)))
                        check(requestRange(lease.url, "bytes=-97").contentEquals(all.takeLast(97).toByteArray()))
                        check(client.snapshots().single().state != "complete") { "Fixture must still be incomplete" }
                        // First actual decoding must also occur before download completion.
                        check(frameHash(root, ffmpeg, lease.url, "0.5") == headHash) { "Head frame did not match fixture" }
                        val afterHead = client.snapshots().single()
                        check(afterHead.state != "complete" && afterHead.downloaded in 1 until afterHead.total) {
                            "Head decode did not demonstrate partial playback: ${afterHead.downloaded}/${afterHead.total} bytes"
                        }
                        println("$extension decoder started with ${afterHead.downloaded}/${afterHead.total} verified bytes")
                        if (args.size == 3) {
                            runProcess(root, 90, args[1], File("tool/stream_test/mpv_seek.py").absolutePath, args[2], lease.url)
                        }
                        client.applyPolicy(offlinePolicy.copy(downloadLimitBytes = 1024 * 1024))
                        for (seek in listOf("21.5", "4.5", "17.5", "2.5", "22.5")) {
                            check(frameHash(root, ffmpeg, lease.url, seek) == frameHash(root, ffmpeg, media.absolutePath, seek)) {
                                "Random seek frame mismatch for $extension at $seek seconds"
                            }
                        }
                        waitFor("native download completion", 55) { client.completedFile("stream", 0) != null }
                        check(client.completedFile("stream", 0)?.readBytes()?.contentEquals(all) == true)
                    }
                }
            }
        }
        println("NativePlaybackTest: $extension real peer, verified head/tail, incomplete decode, random seeks and complete bytes passed" +
            if (args.size == 3) "; mpv seek passed" else "")
    }

    private fun requestRange(url: String, range: String): ByteArray {
        val req = URI(url).toURL().openConnection() as HttpURLConnection
        try {
            req.connectTimeout = 3000
            req.readTimeout = 30_000
            req.setRequestProperty("Range", range)
            check(req.responseCode == 206) { "Native verified chunk not available (HTTP ${req.responseCode})" }
            return req.inputStream.use { it.readBytes() }
        } finally {
            req.disconnect()
        }
    }

    private fun frameHash(root: File, ffmpeg: String, input: String, seek: String): String {
        val output = runProcess(
            root, 70, ffmpeg, "-hide_banner", "-loglevel", "error", "-probesize", "65536", "-analyzeduration", "1000000", "-ss", seek, "-i", input,
            "-frames:v", "1", "-an", "-threads", "1", "-f", "hash", "-hash", "SHA256", "-",
        )
        return Regex("SHA256=[0-9a-fA-F]{64}").find(output)?.value ?: error("Decoder returned no frame hash")
    }

    private fun runProcess(root: File, seconds: Long, vararg command: String): String {
        // Do not put FFmpeg logs on stdout: failures can quote the playback capability URL.
        val output = File.createTempFile("decoder-", ".txt", root)
        try {
            val process = ProcessBuilder(*command).redirectErrorStream(true).redirectOutput(output).start()
            if (!process.waitFor(seconds, TimeUnit.SECONDS)) {
                process.destroyForcibly()
                process.waitFor()
                error("Decoder exceeded test timeout")
            }
            check(process.exitValue() == 0) {
                val phase = when {
                    "lavfi" in command -> "generating fixture"
                    "-f" in command && "hash" in command -> "decoding reference frame"
                    else -> "verifying mpv seeks"
                }
                val safeDetail = Regex("""(?:libmpv (?:failed during [a-zA-Z0-9-]+ \(-[0-9]+\)|ended during [a-zA-Z0-9 .]+|did not reach [a-zA-Z0-9 .]+)|OSError: \[WinError [0-9]+\])""").find(output.readText())?.value
                "Decoder failed while $phase (exit ${process.exitValue()})${safeDetail?.let { ": $it" } ?: ""}"
            }
            return output.readText()
        } finally {
            output.delete()
        }
    }

    private fun waitFor(stage: String, seconds: Long, condition: () -> Boolean) {
        val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds)
        do {
            if (condition()) return
            Thread.sleep(40)
        } while (System.nanoTime() < until)
        error("Timed out waiting for $stage")
    }

    private fun torrentFor(name: String, content: ByteArray): ByteArray {
        val hashes = ByteArrayOutputStream()
        val sha = MessageDigest.getInstance("SHA-1") // BEP 3 per-piece digests.
        for (offset in content.indices step PIECE) {
            sha.update(content, offset, minOf(PIECE, content.size - offset))
            hashes.write(sha.digest())
        }
        val result = ByteArrayOutputStream()
        result.write("d4:infod6:lengthi${content.size}e4:name${name.length}:$name".toByteArray())
        result.write("12:piece lengthi${PIECE}e6:pieces${hashes.size()}:".toByteArray())
        result.write(hashes.toByteArray())
        result.write("7:privatei1eee".toByteArray())
        return result.toByteArray()
    }
}
