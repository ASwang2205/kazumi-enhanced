package com.example.kazumi.torrent

import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/** Standalone JVM tests using only self-created data and BT peers on IPv4 loopback. */
object NativeTorrentEngineTest {
    private const val PIECE = 16_384

    @JvmStatic
    fun main(args: Array<String>) {
        val work = File("build/engine").apply { mkdirs() }
        val root = Files.createTempDirectory(work.toPath(), "native-test-").toFile()
        try {
            val content = ByteArray(PIECE * 8 + 491) { ((it * 739 + it / 128) xor 94).toByte() }
            val name = "fixture.mkv"
            val meta = torrent(name, content)
            val identity = NativeTorrentEngine.inspectTorrent(meta).infoHash
            check(NativeTorrentEngine.inspectTorrent(meta).files.single().length == content.size.toLong())
            check(runCatching { NativeTorrentEngine.inspectTorrent(torrent("../unsafe", content)) }.isFailure)
            check(runCatching { NativeTorrentEngine.inspectTorrent(torrent("CON.txt", content)) }.isFailure)
            val seedRoot = File(root, "seed")
            val seedFile = File(seedRoot, "tasks/seed/data/$name")
            seedFile.parentFile.mkdirs()
            seedFile.writeBytes(content)
            val clientRoot = File(root, "client")
            NativeTorrentEngine(seedRoot, offlineTest = true).use { seed ->
                seed.addTorrent("seed", meta, setOf(0))
                waitFor("offline hash check") { seed.completedFile("seed", 0) != null }
                seed.applyPolicy(TorrentPolicy(networkAllowed = true, seedAfterCompletion = true, minFreeBytes = 0))
                NativeTorrentEngine(clientRoot, offlineTest = true).use { client ->
                    check(runCatching { client.addTorrent("../escape", meta, setOf(0)) }.isFailure)
                    client.applyPolicy(TorrentPolicy(networkAllowed = true, minFreeBytes = 0))
                    waitFor("local peer listen") { seed.testListenPort() >= 1024 }
                    client.addMagnet("download", "magnet:?xt=urn:btih:$identity&x.pe=192.0.2.1:81&ws=http%3A%2F%2F127.0.0.1")
                    client.connectTestPeer("download", "127.0.0.1", seed.testListenPort())
                    waitFor("magnet preview") { client.snapshots().single().state == "selecting" }
                    check(client.payloadTraffic().first == 0L)
                    check(client.snapshots().single().metadata?.infoHash == identity)
                    client.selectFiles("download", setOf(0))
                    client.pin("download")
                    client.connectTestPeer("download", "127.0.0.1", seed.testListenPort())
                    waitFor("selected download") { client.completedFile("download", 0) != null }
                    val source = client.pieceSource("download", 0)
                    val bytes = ByteArray(100)
                    val context = PieceReadContext(System.nanoTime() + TimeUnit.SECONDS.toNanos(5)) { false }
                    check(source.readAt(PIECE.toLong() - 23L, bytes, 0, bytes.size, context) == 23)
                    check(bytes.copyOf(23).contentEquals(content.copyOfRange(PIECE - 23, PIECE)))
                    check(client.completedFile("download", 0)?.readBytes()?.contentEquals(content) == true)
                    check(client.payloadTraffic().second == 0L)
                    client.pause("download")
                }
            }
            NativeTorrentEngine(clientRoot, offlineTest = true).use { client ->
                check(client.testListenPort() == 0)
                waitFor("offline recovery and verification") { client.completedFile("download", 0) != null }
                check(client.snapshots().single().pinned)
                check(client.snapshots().single().metadata?.infoHash == identity)
                client.verify("download")
                waitFor("explicit verification while paused") { client.completedFile("download", 0) != null }
            }
            val oldPath = File(clientRoot, "tasks/download/data/$name")
            oldPath.writeBytes(ByteArray(content.size))
            NativeTorrentEngine(clientRoot, offlineTest = true).use { client ->
                waitFor("corrupt sparse file rejection") { client.snapshots().single().state == "paused" }
                check(client.completedFile("download", 0) == null)
                client.remove("download", deleteData = false)
                check(oldPath.exists())
            }
            NativeTorrentEngine(seedRoot, offlineTest = true).use { seed ->
                waitFor("seed recovery before deletion") { seed.completedFile("seed", 0) != null }
                seed.remove("seed", deleteData = true)
                check(!seedFile.exists() && seed.snapshots().isEmpty())
            }
            // Simulate a crash after persistence but before filesystem cleanup.
            val crashRoot = File(root, "crash")
            val crashStore = TorrentTaskStore(crashRoot)
            val pendingFile = File(crashStore.data("pending"), name)
            pendingFile.writeBytes(content)
            crashStore.saveMetadata("pending", meta)
            crashStore.save(TorrentTaskRecord("pending", "magnet:?xt=urn:btih:$identity", emptyList(), setOf(0)))
            crashStore.markRemoval("pending", deleteData = true)
            NativeTorrentEngine(crashRoot, offlineTest = true).use { recovering ->
                check(recovering.wasRemoved("pending"))
                check(!pendingFile.exists() && recovering.snapshots().isEmpty())
                recovering.remove("pending", deleteData = true) // durable idempotence after restart
            }
            println("NativeTorrentEngineTest: loopback transfer, offline verification, zero upload, corrupt file, and durable removal passed")
        } finally { root.deleteRecursively() }
    }

    private fun waitFor(stage: String, condition: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
        while (!condition()) {
            check(System.nanoTime() < deadline) { "Timed out: $stage" }
            Thread.sleep(50)
        }
    }

    private fun torrent(name: String, content: ByteArray): ByteArray {
        val sha = MessageDigest.getInstance("SHA-1")
        val hashes = ByteArrayOutputStream()
        for (offset in content.indices step PIECE) {
            sha.update(content, offset, minOf(PIECE, content.size - offset))
            hashes.write(sha.digest())
        }
        return ByteArrayOutputStream().apply {
            write("d4:infod6:lengthi${content.size}e4:name${name.toByteArray().size}:$name".toByteArray())
            write("12:piece lengthi${PIECE}e6:pieces${hashes.size()}:".toByteArray())
            write(hashes.toByteArray())
            write("ee".toByteArray())
        }.toByteArray()
    }
}
