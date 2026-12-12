package app.velum

/** Decisions only. The service worker owns the saved request and the TUN. */
internal enum class Recovery {
    HOLD_SCOPE, RETRY_ACCEPTED, KEEP_ACTIVE, STOP;

    companion object {
        fun decide(
            scopeInvalid: Boolean, hasTunnel: Boolean, hasEngine: Boolean,
            hasAccepted: Boolean, automatic: Boolean, retryable: Boolean
        ): Recovery = when {
            scopeInvalid -> if (hasTunnel) HOLD_SCOPE else STOP
            // A failed manual candidate can leave an FD without an engine.
            // Only the last accepted body may be restarted on that descriptor.
            hasAccepted && hasTunnel && !hasEngine -> RETRY_ACCEPTED
            automatic && hasAccepted && (retryable || hasEngine) -> RETRY_ACCEPTED
            hasEngine -> KEEP_ACTIVE
            else -> STOP
        }
    }
}

/** Ignore redundant network callbacks that would postpone a queued retry. */
internal class RetrySchedule {
    private var generation = -1L
    private var due = Long.MAX_VALUE
    private var failures = 0

    fun reserve(id: Long, now: Long, delayMillis: Long): Boolean {
        if (generation == id && due <= now + delayMillis) return false
        generation = id
        due = now + delayMillis
        return true
    }

    fun clearDeadline() { due = Long.MAX_VALUE }
    fun resetBackoff() { failures = 0 }
    fun nextSeconds(): Long {
        val delay = minOf(300L, 5L shl failures)
        failures = minOf(failures + 1, 6)
        return delay
    }
}
