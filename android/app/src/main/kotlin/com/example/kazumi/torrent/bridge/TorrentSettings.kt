package com.example.kazumi.torrent

import org.json.JSONObject

internal data class TorrentSettings(
    val enabled: Boolean = false,
    val allowMetered: Boolean = false,
    val upload: Boolean = false,
    val seeding: Boolean = false,
    val prefetch: Boolean = false,
    val uploadKiB: Int = 64,
    val downloadKiB: Int = 10240,
    val maxActive: Int = 2,
    val dailyMiB: Long = 0,
) {
    fun toMap(): Map<String, Any> = mapOf(
        "enabled" to enabled, "allowMetered" to allowMetered, "upload" to upload,
        "seeding" to seeding, "prefetch" to prefetch, "uploadKiB" to uploadKiB,
        "downloadKiB" to downloadKiB, "maxActive" to maxActive, "dailyMiB" to dailyMiB,
    )

    companion object {
        fun read(raw: String?): TorrentSettings = try {
            val json = JSONObject(raw ?: "{}")
            TorrentSettings(
                json.optBoolean("enabled"), json.optBoolean("allowMetered"), json.optBoolean("upload"),
                json.optBoolean("seeding"), json.optBoolean("prefetch"),
                json.optInt("uploadKiB", 64).coerceIn(1, 102400),
                json.optInt("downloadKiB", 10240).coerceIn(16, 102400),
                json.optInt("maxActive", 2).coerceIn(1, 8),
                json.optLong("dailyMiB", 0).coerceIn(0, 1048576),
            )
        } catch (_: Exception) { TorrentSettings() }

        fun fromArgs(args: BridgeArgs) = TorrentSettings(
            args.flag("enabled"), args.flag("allowMetered"), args.flag("upload"),
            args.flag("seeding"), args.flag("prefetch"),
            args.number("uploadKiB", 1, 102400).toInt(),
            args.number("downloadKiB", 16, 102400).toInt(),
            args.number("maxActive", 1, 8).toInt(),
            args.number("dailyMiB", 0, 1048576),
        )
    }
}
