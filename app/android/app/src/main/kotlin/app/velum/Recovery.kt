package app.velum

/** A queued notification action can outlive the tunnel and even its service. */
internal enum class NotificationStop {
    END_SESSION, KEEP_STICKY, STOP_IDLE;

    companion object {
        fun decide(
            state: String, hasPending: Boolean, hasTunnel: Boolean, alwaysOn: () -> Boolean?
        ): NotificationStop {
            if (hasPending) return KEEP_STICKY
            if (state == "disconnected" || state == "error") return STOP_IDLE
            // Android can report false before establish(), including for Always-on.
            if (!hasTunnel || (state != "running" && state != "reconnecting")) return KEEP_STICKY
            val enabled = try { alwaysOn() } catch (_: RuntimeException) { null }
            return if (enabled == false) END_SESSION else KEEP_STICKY
        }
    }
}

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

/** Only the main looper advances the generation. The worker reads it during retries and handoffs. */
internal class SessionGeneration {
    private var sequence = 0L
    @Volatile var current = 0L
        private set

    fun advance(dispatch: (Long) -> Boolean = { true }): Long {
        // Never reuse an operation ID, even if Android rejected the start.
        // Publishing it early would cancel the previous session's queued retry.
        val id = ++sequence
        check(dispatch(id))
        current = id
        return id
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

internal interface SessionStorage {
    fun read(): String
    fun save(body: String)
    fun clear()
}

// The native engine can disappear while the accepted request is still owned
// by this service. Keep the public fingerprint with that request, never with
// a rejected candidate. Avoid a data class that would print the private body.
internal class SessionRequest(val body: String, uri: String) {
    val fingerprint = java.security.MessageDigest.getInstance("SHA-256")
        .digest(uri.toByteArray()).take(8).joinToString("") { "%02x".format(it) }

    fun persist(previous: SessionRequest?, disk: SessionStorage, current: () -> Boolean): Boolean {
        if (!current()) return false
        if (previous?.body == body) return true
        var committed = false
        try {
            disk.save(body)
            check(disk.read() == body)
            committed = current()
            return committed
        } finally {
            // Cancellation can race the filesystem commit. Never leave the
            // rejected candidate as the next Always-on restore on that path.
            if (!committed) {
                val restored = previous != null && runCatching {
                    if (runCatching { disk.read() }.getOrNull() != previous.body) disk.save(previous.body)
                    disk.read() == previous.body
                }.getOrDefault(false)
                if (!restored) disk.clear()
            }
        }
    }
}

internal fun <T> requireSameScope(established: T?, requested: T) {
    require(established == null || established == requested)
}
