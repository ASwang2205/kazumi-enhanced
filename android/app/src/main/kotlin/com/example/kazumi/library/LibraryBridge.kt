package com.example.kazumi.library

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.FileNotFoundException
import java.security.MessageDigest
import java.util.concurrent.Executors

/** Read-only Android Storage Access Framework bridge; never receives or deletes file paths. */
class LibraryBridge(private val activity: Activity, messenger: BinaryMessenger) {
    companion object {
        private const val CHANNEL = "com.predidit.kazumi/enhanced/library"
        private const val VERSION = 1
        private const val PICK_VIDEO = 55261
        private const val READ = Intent.FLAG_GRANT_READ_URI_PERMISSION
    }

    private val context = activity.applicationContext
    private val resolver = context.contentResolver
    private val handler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val grants = context.getSharedPreferences("enhanced_media_grants", Context.MODE_PRIVATE)
    private val channel = MethodChannel(messenger, CHANNEL)
    private var picker: MethodChannel.Result? = null
    @Volatile private var disposed = false

    init {
        channel.setMethodCallHandler(::onMethodCall)
    }

    private fun onMethodCall(call: MethodCall, reply: MethodChannel.Result) {
        if (call.method == "version") {
            reply.success(VERSION)
            return
        }
        val args = call.arguments as? Map<*, *>
        val request = args?.get("requestId") as? String
        val session = args?.get("sessionId") as? String
        if (args?.get("version") != VERSION || request.isNullOrBlank() || request.length > 64 ||
            session.isNullOrBlank() || session.length > 64) {
            reply.error("library-version", "Unsupported library request", null)
            return
        }
        val header = mapOf("version" to VERSION, "requestId" to request, "sessionId" to session)
        val result = object : MethodChannel.Result {
            override fun success(value: Any?) = reply.success(header + ("data" to value))
            override fun error(code: String, message: String?, details: Any?) = reply.error(code, message, header)
            override fun notImplemented() = reply.notImplemented()
        }
        when (call.method) {
            "pick" -> pick(result)
            "status" -> run(result) {
                val values = call.argument<List<String>>("uris").orEmpty()
                require(values.size <= 128)
                val allowed = persistedReadGrants()
                values.map { value ->
                    val uri = parse(value)
                    if (uri in allowed) status(uri) else null
                }
            }
            "probe" -> run(result, if (args["hash"] == true) 1_800_000L else 60_000L) {
                val uri = parse(call.argument<String>("uri"))
                checkGrant(uri)
                probe(uri, call.argument<Boolean>("hash") == true)
            }
            "releaseGrant" -> run(result) {
                val uri = parse(call.argument<String>("uri"))
                releaseOwnedGrant(uri)
                null
            }
            else -> result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun pick(result: MethodChannel.Result) {
        if (picker != null) {
            result.error("library-busy", "The media picker is already open", null)
            return
        }
        picker = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("video/*", "application/octet-stream", "application/x-matroska", "application/mp4"))
                addFlags(READ or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            }
            activity.startActivityForResult(intent, PICK_VIDEO)
        } catch (_: Exception) {
            picker = null
            result.error("library-picker", "The system media picker could not be opened", null)
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_VIDEO) return false
        val result = picker ?: return true
        picker = null
        val picked = data?.data
        if (resultCode != Activity.RESULT_OK || data == null || picked == null) {
            result.success(null)
            return true
        }
        run(result) {
            val uri = parse(picked.toString())
            val alreadyGranted = uri in persistedReadGrants()
            if (!alreadyGranted) {
                if (data.flags and READ == 0) throw SecurityException()
                resolver.takePersistableUriPermission(uri, READ)
                grants.edit().putBoolean(uri.toString(), true).apply()
            }
            try {
                probe(uri, false).also {
                    if (disposed || Thread.currentThread().isInterrupted) throw InterruptedException()
                }
            } catch (e: Exception) {
                if (!alreadyGranted) releaseOwnedGrant(uri)
                throw e
            }
        }
        return true
    }

    private fun releaseOwnedGrant(uri: Uri) {
        if (!grants.getBoolean(uri.toString(), false)) return
        try {
            if (uri in persistedReadGrants()) resolver.releasePersistableUriPermission(uri, READ)
            grants.edit().remove(uri.toString()).apply()
        } catch (_: SecurityException) {
            // Revoked outside this app; there is no additional grant to revoke.
            grants.edit().remove(uri.toString()).apply()
        }
    }

    private fun parse(value: String?): Uri {
        require(value != null && value.length <= 8192)
        val uri = Uri.parse(value)
        require(uri.scheme == "content" && !uri.authority.isNullOrEmpty())
        return uri
    }

    private fun persistedReadGrants(): Set<Uri> = resolver.persistedUriPermissions
        .filter { it.isReadPermission }
        .map { it.uri }
        .toSet()

    private fun checkGrant(uri: Uri) {
        if (uri !in persistedReadGrants()) throw SecurityException()
    }

    private fun status(uri: Uri): Map<String, Any?>? = try {
        resolver.openAssetFileDescriptor(uri, "r")?.use { fd ->
            val info = documentInfo(uri)
            val size = info.size ?: fd.length.takeIf { it >= 0 }
            if (size == 0L) null else mapOf(
                "uri" to uri.toString(), "sizeBytes" to size, "modifiedMs" to info.modified
            )
        }
    } catch (_: Exception) { null }

    private data class DocumentInfo(val title: String?, val size: Long?, val modified: Long?)

    private fun documentInfo(uri: Uri): DocumentInfo {
        return resolver.query(uri, null, null, null, null)?.use { cursor ->
            if (!cursor.moveToFirst()) return@use null
            fun number(name: String): Long? = cursor.getColumnIndex(name).takeIf { it >= 0 }
                ?.takeUnless { cursor.isNull(it) }?.let { cursor.getLong(it) }?.takeIf { it >= 0 }
            val title = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }
                ?.takeUnless { cursor.isNull(it) }?.let { cursor.getString(it) }
            DocumentInfo(title, number(OpenableColumns.SIZE), number(DocumentsContract.Document.COLUMN_LAST_MODIFIED))
        } ?: DocumentInfo(null, null, null)
    }

    private fun probe(uri: Uri, includeHash: Boolean): Map<String, Any?> {
        val before = documentInfo(uri)
        val out = mutableMapOf<String, Any?>("uri" to uri.toString(), "title" to (before.title ?: "本地视频"))
        out["sizeBytes"] = before.size
        out["modifiedMs"] = before.modified
        resolver.openAssetFileDescriptor(uri, "r")?.use { fd ->
            val length = fd.length
            if (out["sizeBytes"] == null && length >= 0) out["sizeBytes"] = length
            if (out["sizeBytes"] == 0L) throw FileNotFoundException()
            val extractor = MediaExtractor()
            try {
                if (fd.declaredLength >= 0) {
                    extractor.setDataSource(fd.fileDescriptor, fd.startOffset, fd.declaredLength)
                } else {
                    extractor.setDataSource(fd.fileDescriptor)
                }
                val tracks = (0 until extractor.trackCount).map { index ->
                    val format = extractor.getTrackFormat(index)
                    mapOf(
                        "index" to index,
                        "mime" to format.text(MediaFormat.KEY_MIME),
                        "language" to format.text(MediaFormat.KEY_LANGUAGE),
                        "durationMs" to format.long(MediaFormat.KEY_DURATION)?.div(1000),
                        "width" to format.int(MediaFormat.KEY_WIDTH),
                        "height" to format.int(MediaFormat.KEY_HEIGHT),
                        "channels" to format.int(MediaFormat.KEY_CHANNEL_COUNT),
                        "sampleRate" to format.int(MediaFormat.KEY_SAMPLE_RATE)
                    )
                }
                out["tracks"] = tracks
                val video = tracks.firstOrNull { (it["mime"] as? String)?.startsWith("video/") == true }
                out["width"] = video?.get("width")
                out["height"] = video?.get("height")
                out["durationMs"] = tracks.mapNotNull { it["durationMs"] as? Long }.maxOrNull()
            } catch (_: Exception) {
                // libmpv may support media that Android’s extractor does not.
            } finally {
                extractor.release()
            }
        } ?: throw FileNotFoundException()

        val retriever = MediaMetadataRetriever()
        try {
            if (out["durationMs"] == null || out["width"] == null || out["height"] == null) {
                retriever.setDataSource(context, uri)
                out["durationMs"] = out["durationMs"] ?: retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                out["width"] = out["width"] ?: retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull()
                out["height"] = out["height"] ?: retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull()
            }
        } catch (_: Exception) {
            // Metadata is optional; retain the system grant for compatible formats.
        } finally {
            runCatching { retriever.release() }
        }

        val extension = before.title?.substringAfterLast('.', "")?.lowercase()
        if (out["width"] == null && resolver.getType(uri)?.startsWith("video/") != true &&
            extension !in setOf("mp4", "mkv", "webm", "avi", "mov", "ts", "m2ts", "mpeg", "mpg", "m4v", "flv", "wmv", "ogv")) {
            throw IllegalArgumentException()
        }

        if (includeHash) {
            val digest = MessageDigest.getInstance("SHA-256")
            var bytes = 0L
            resolver.openInputStream(uri)?.use { input ->
                val buffer = ByteArray(256 * 1024)
                while (true) {
                    if (disposed || Thread.currentThread().isInterrupted) throw InterruptedException()
                    val count = input.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                    bytes += count
                }
            } ?: throw FileNotFoundException()
            val size = out["sizeBytes"] as? Long
            val after = documentInfo(uri)
            if (bytes <= 0 || (size != null && bytes != size) || before.size != after.size || before.modified != after.modified) {
                throw IllegalStateException()
            }
            out["sizeBytes"] = bytes
            out["sha256"] = digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
        }
        return out
    }

    private fun MediaFormat.int(key: String): Int? = runCatching { getInteger(key) }.getOrNull()
    private fun MediaFormat.long(key: String): Long? = runCatching { getLong(key) }.getOrNull()
    private fun MediaFormat.text(key: String): String? = runCatching { getString(key) }.getOrNull()

    private fun run(result: MethodChannel.Result, timeoutMs: Long = 60_000L, work: () -> Any?) {
        // Success, timeout and disposal arbitrate only on the main looper. A
        // slow document provider cannot publish a late value after timeout.
        var completed = false
        lateinit var deadline: Runnable
        fun deliver(action: () -> Unit) {
            handler.post {
                handler.removeCallbacks(deadline)
                if (!completed && !disposed) {
                    completed = true
                    action()
                }
            }
        }
        val pending = worker.submit {
            try {
                val value = work()
                deliver { result.success(value) }
            } catch (e: Exception) {
                val error = when (e) {
                    is SecurityException -> "library-grant" to "Read permission is missing or cannot be retained"
                    is FileNotFoundException -> "library-unavailable" to "The file is no longer available"
                    is IllegalArgumentException -> "library-input" to "Select a readable video document"
                    else -> "library-io" to "The media could not be read or verified"
                }
                deliver { result.error(error.first, error.second, null) }
            }
        }
        deadline = Runnable {
            if (!completed && !disposed) {
                completed = true
                pending.cancel(true)
                result.error("library-timeout", "Document provider timed out", null)
            }
        }
        handler.postDelayed(deadline, timeoutMs)
    }

    fun dispose() {
        disposed = true
        handler.removeCallbacksAndMessages(null)
        channel.setMethodCallHandler(null)
        picker?.success(null)
        picker = null
        worker.shutdownNow()
    }
}
