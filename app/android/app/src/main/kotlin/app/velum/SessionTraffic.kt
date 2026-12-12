package app.velum

/** One successful profile start. Reads run on the VPN worker, status only reads the cache. */
internal class SessionTraffic private constructor(
    val source: String,
    private val read: () -> Counters?,
    private val baseline: Counters
) {
    data class Counters(val tx: Long, val rx: Long)
    private data class Reading(val at: Long, val bytes: Long)
    @Volatile private var cached: Reading? = null
    private var previous: Counters? = baseline

    companion object {
        private fun sample(read: () -> Counters?): Counters? = try {
            read()?.takeIf { it.tx >= 0 && it.rx >= 0 }
        } catch (_: Exception) {
            // Permission and system-service failures must not break VPN commands.
            null
        }

        fun start(tun: () -> Counters?, uid: () -> Counters?): SessionTraffic? {
            // Choose once. Never mix interface bytes with application counters.
            sample(tun)?.let { return SessionTraffic("tun", tun, it) }
            return sample(uid)?.let { SessionTraffic("uid", uid, it) }
        }
    }

    fun update(now: Long) {
        val last = previous ?: return
        val current = sample(read)
        if (current == null || current.tx < last.tx || current.rx < last.rx) {
            // Once the interface disappears or a counter resets, the original
            // session total cannot be reconstructed, even if it increases again.
            previous = null
            cached = null
            return
        }
        previous = current
        val tx = current.tx - baseline.tx
        val rx = current.rx - baseline.rx
        cached = if ((tx > 0 || rx > 0) && tx <= Long.MAX_VALUE - rx) Reading(now, tx + rx) else null
    }

    // Hide stale data after two missed three-second status polls.
    fun bytes(now: Long): Long? = cached?.takeIf { now - it.at in 0..6000L }?.bytes
}
