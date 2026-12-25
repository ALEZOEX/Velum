package app.velum

/** One successful profile start. Reads run on the VPN worker, status only reads the cache. */
internal class SessionTraffic private constructor(
    val source: String,
    private val read: () -> Counters?,
    private val baseline: Counters
) {
    data class Counters(val tx: Long, val rx: Long)
    data class Rates(val download: Long, val upload: Long)
    data class Reading(val at: Long, val bytes: Long, val rates: Rates?)
    @Volatile private var cached: Reading? = null
    private var previous: Counters? = baseline

    companion object {
        // Two three-second status polls. Don't average across a suspended UI.
        private const val MAX_AGE_MS = 6000L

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
        // Use the time between actual worker samples, not the UI poll interval.
        // Keep zero-byte samples as a baseline, but don't publish empty totals.
        val elapsed = cached?.let { now - it.at } ?: 0L
        val received = current.rx - last.rx
        val sent = current.tx - last.tx
        val rates = if (elapsed in 1..MAX_AGE_MS && maxOf(received, sent) <= Long.MAX_VALUE / 1000) {
            Rates(download = received * 1000 / elapsed, upload = sent * 1000 / elapsed)
        } else null
        cached = if (tx <= Long.MAX_VALUE - rx) Reading(now, tx + rx, rates) else null
    }

    fun reading(now: Long): Reading? = cached?.takeIf { it.bytes > 0 && now - it.at in 0..MAX_AGE_MS }
}
