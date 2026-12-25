package com.example.kazumi.torrent

import java.io.InterruptedIOException
import java.util.concurrent.TimeUnit

/** A single file view. Offsets are file-relative and returned bytes must be verified. */
interface PieceSource {
    val length: Long
    val contentType: String get() = "application/octet-stream"

    /**
     * Copy 1..[byteCount] verified bytes or throw. -1 is only valid at exact EOF.
     * Block only in bounded waits and recheck [context] before waiting or reading.
     * Multiple independent player requests can call this method concurrently.
     */
    fun readAt(
        offset: Long,
        destination: ByteArray,
        destinationOffset: Int,
        byteCount: Int,
        context: PieceReadContext,
    ): Int
}

class PieceTimeoutException : InterruptedIOException("Verified piece is not available yet")
class PieceReadCancelledException : InterruptedIOException("Playback read cancelled")

/** Deadline covers a single chunk, not the lifetime of a playback HTTP response. */
class PieceReadContext internal constructor(
    private val deadlineNanos: Long,
    private val isCancelled: () -> Boolean,
) {
    val cancelled: Boolean get() = isCancelled() || Thread.currentThread().isInterrupted

    fun remainingMillis(): Long {
        val nanos = deadlineNanos - System.nanoTime()
        return if (nanos <= 0) 0 else TimeUnit.NANOSECONDS.toMillis(nanos - 1) + 1
    }

    fun checkActive() {
        if (cancelled) throw PieceReadCancelledException()
        if (remainingMillis() == 0L) throw PieceTimeoutException()
    }
}
