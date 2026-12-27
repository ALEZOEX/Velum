package app.velum

// Keep credentials out of exception text, cancellation messages and toString().
internal class ProxyCheckRequest private constructor(
    val id: Long, val body: String?, val profile: String?, val source: String?
) {
    companion object {
        private val marker = Regex("[0-9a-f]{16}")

        private fun id(value: Any?): Long? = when (value) {
            is Int -> value.toLong()
            is Long -> value
            else -> null
        }?.takeIf { it > 0 }

        fun cancellation(value: Any?): Long? {
            val args = value as? Map<*, *> ?: return null
            return if (args.size == 1) id(args["id"]) else null
        }

        fun parse(value: Any?): ProxyCheckRequest? {
            val args = value as? Map<*, *> ?: return null
            val id = id(args["id"]) ?: return null
            if ("request" in args) {
                val body = args["request"] as? String ?: return null
                if (args.size != 2 || body.length !in 1..MAX_SESSION_CHARS) return null
                return ProxyCheckRequest(id, body, null, null)
            }
            val profile = args["activeProfile"] as? String ?: return null
            val source = args["activeSource"] as? String
            if (!marker.matches(profile) || args.size != (if (source == null) 2 else 3) ||
                (source != null && source != "local" && !marker.matches(source))) return null
            return ProxyCheckRequest(id, null, profile, source)
        }
    }
}

/**
 * A Flutter request number is local to one engine. The native number must
 * never be recycled, including when a new Activity starts again at one.
 */
internal class ProbeGate {
    class Ticket(val owner: Any, val request: Long, val number: Long)

    private var sequence = 0L
    @Volatile private var running: Ticket? = null
    private var interrupt: (() -> Unit)? = null
    val idle get() = running == null

    @Synchronized fun start(owner: Any, request: Long): Ticket? {
        if (request <= 0 || !idle) return null
        return Ticket(owner, request, ++sequence).also { running = it }
    }

    fun current(job: Ticket) = running === job

    // A worker must arm the next cancellation hook before starting I/O.
    @Synchronized fun watch(job: Ticket, cancel: () -> Unit): Boolean {
        if (!current(job)) return false
        interrupt = cancel
        return true
    }

    @Synchronized fun finish(job: Ticket): Boolean {
        if (!current(job)) return false
        running = null
        interrupt = null
        return true
    }

    fun cancel(owner: Any? = null, request: Long? = null) {
        val action = synchronized(this) {
            val job = running ?: return
            if (owner != null && job.owner !== owner || request != null && job.request != request) return
            val action = interrupt
            finish(job)
            action
        }
        action?.invoke()
    }
}

// Proof belongs to exactly one running snapshot, never the saved profile.
// A manual HTTPS success is an observation, not continuous monitoring.
internal class ProxyProof {
    private class Result(val at: Long, val ms: Int)
    private var result: Result? = null
    @Volatile var lost = false
        private set

    // A pending switch can keep the reader alive. A stop permanently
    // invalidates its generation even when another start follows immediately.
    fun permitsDial(generation: SessionGeneration, reader: Long, revoked: Boolean) =
        !lost && !revoked && !generation.forgotten(reader)

    @Synchronized fun clear() { result = null }

    // A replacement uplink has its own snapshot. No queued main-looper
    // completion may revalidate the old one after onLost.
    @Synchronized fun loseUplink() {
        lost = true
        result = null
    }

    @Synchronized fun record(at: Long, ms: Int, now: Long = at): Boolean {
        result = if (!lost && ms in 1..8000 && fresh(at, now)) Result(at, ms) else null
        return result != null
    }

    @Synchronized fun read(now: Long) = result?.takeIf { fresh(it.at, now) }?.ms

    companion object {
        fun fresh(at: Long, now: Long) = now - at in 0L until 60_000L
    }
}

internal fun NetworkEvent.enqueue(
    worker: java.util.concurrent.Executor, selectedProof: ProxyProof?, action: Runnable
) {
    // Recovery may be queued behind a DNS lookup. Withdraw the proof now,
    // leaving all reader and TUN ownership changes on the serial worker.
    if (this == NetworkEvent.LOST) selectedProof?.loseUplink()
    worker.execute(action)
}
