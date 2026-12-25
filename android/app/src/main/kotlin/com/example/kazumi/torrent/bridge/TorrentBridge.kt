package com.example.kazumi.torrent

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.util.UUID

/** Versioned, argument-checked transport; all engine work runs on the runtime worker. */
class TorrentBridge(private val activity: Activity, messenger: BinaryMessenger) : Closeable {
    private val runtime = TorrentRuntime.get(activity)
    private val methods = MethodChannel(messenger, "$CHANNEL/methods")
    private val events = EventChannel(messenger, "$CHANNEL/events")
    private val main = Handler(Looper.getMainLooper())
    private val owner = UUID.randomUUID().toString()
    private var subscription: String? = null
    private var closed = false

    init {
        methods.setMethodCallHandler(::invoke)
        events.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
                cancelSubscription()
                val args = BridgeArgs(arguments)
                try {
                    args.checkVersion()
                    val session = args.id("sessionId")
                    subscription = session
                    runtime.observe(owner, session) { event ->
                        main.post { if (subscription == session && !closed) sink.success(event) }
                    }
                } catch (error: TorrentFault) {
                    sink.error(error.code, null, null)
                }
            }

            override fun onCancel(arguments: Any?) = cancelSubscription()
        })
    }

    private fun cancelSubscription() {
        subscription = null
        runtime.unobserve(owner)
    }

    private fun invoke(call: MethodCall, result: MethodChannel.Result) {
        val args = BridgeArgs(call.arguments)
        val requestId: String
        val sessionId: String
        try {
            args.checkVersion()
            requestId = args.id("requestId")
            sessionId = args.id("sessionId")
        } catch (error: TorrentFault) {
            result.error(error.code, null, null)
            return
        }
        fun envelope() = mapOf("version" to VERSION, "requestId" to requestId, "sessionId" to sessionId)
        try {
            // These must be requested from the calling Activity, not a worker.
            when (call.method) {
                "requestNotifications" -> {
                    if (Build.VERSION.SDK_INT >= 33 &&
                        activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                    ) activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 6196)
                    result.success(envelope())
                    return
                }
                "beginTransfers" -> {
                    TorrentService.request(activity)
                    result.success(envelope())
                    return
                }
            }
        } catch (_: RuntimeException) {
            result.error("BACKGROUND_RESTRICTED", null, envelope())
            return
        }
        runtime.execute {
            try {
                val value = runtime.command(owner, call.method, args)
                main.post { if (!closed) result.success(envelope() + mapOf("data" to value)) }
            } catch (failure: Throwable) {
                val code = faultCode(failure)
                main.post { if (!closed) result.error(code, null, envelope()) }
            }
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        cancelSubscription()
        runtime.dropOwner(owner)
    }

    companion object {
        private const val CHANNEL = "com.example.kazumi/enhanced/torrent"
        internal const val VERSION = 1
    }
}

internal class TorrentFault(val code: String) : RuntimeException(code)

internal class BridgeArgs(raw: Any?) {
    private val args = raw as? Map<*, *> ?: emptyMap<Any, Any>()

    fun checkVersion() {
        if (args["version"] != TorrentBridge.VERSION) throw TorrentFault("UNSUPPORTED_VERSION")
    }

    fun id(key: String): String = text(key, 128).also {
        if (!it.matches(Regex("[a-zA-Z0-9_-]{1,128}"))) throw TorrentFault("INVALID_ARGUMENT")
    }

    fun text(key: String, limit: Int, optional: Boolean = false): String {
        val item = args[key] ?: if (optional) return "" else throw TorrentFault("INVALID_ARGUMENT")
        val text = item as? String ?: throw TorrentFault("INVALID_ARGUMENT")
        if (text.length > limit || (!optional && text.isBlank()) || text.any { it.isISOControl() }) {
            throw TorrentFault("INVALID_ARGUMENT")
        }
        return text
    }

    fun flag(key: String, default: Boolean = false): Boolean {
        val value = args[key] ?: return default
        return value as? Boolean ?: throw TorrentFault("INVALID_ARGUMENT")
    }

    fun number(key: String, min: Long, max: Long, default: Long? = null): Long {
        val value = when (val item = args[key]) {
            null -> return default ?: throw TorrentFault("INVALID_ARGUMENT")
            is Int -> item.toLong()
            is Long -> item
            else -> throw TorrentFault("INVALID_ARGUMENT")
        }
        if (value !in min..max) throw TorrentFault("INVALID_ARGUMENT")
        return value
    }

    fun files(): Set<Int> {
        val raw = args["files"] as? List<*> ?: throw TorrentFault("INVALID_ARGUMENT")
        if (raw.isEmpty() || raw.size > 128) throw TorrentFault("INVALID_ARGUMENT")
        return raw.map {
            if (it !is Int || it !in 0..1_000_000) throw TorrentFault("INVALID_ARGUMENT")
            it
        }.toSet()
    }

    fun metainfo(): ByteArray {
        val value = args["bytes"] as? ByteArray ?: throw TorrentFault("INVALID_ARGUMENT")
        if (value.size !in 1..(8 * 1024 * 1024)) throw TorrentFault("INVALID_METAINFO")
        return value
    }
}

internal fun faultCode(failure: Throwable): String = when (failure) {
    is TorrentFault -> failure.code
    is java.io.IOException -> "STORAGE_FAILED"
    is IllegalArgumentException -> "INVALID_OR_DUPLICATE_TORRENT"
    is LinkageError -> "ENGINE_UNAVAILABLE"
    is SecurityException -> "PERMISSION_DENIED"
    else -> "TRANSFER_FAILED"
}
