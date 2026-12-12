package app.velum

// No Android SDK stubs. Run with scripts/test-android-recovery.sh.
fun main() {
    // Invalid package selection from either a manual or system start must
    // never fall back to a different per-app policy.
    for (automatic in listOf(false, true)) {
        check(Recovery.decide(true, true, true, true, automatic, false) == Recovery.HOLD_SCOPE)
        check(Recovery.decide(true, false, false, true, automatic, false) == Recovery.STOP)
        // The native handoff failed after stopping the old engine. Hold the FD.
        check(Recovery.decide(false, true, false, true, automatic, true) == Recovery.RETRY_ACCEPTED)
    }
    // A failed first manual connection is not a request for automatic retry.
    check(Recovery.decide(false, true, false, false, false, true) == Recovery.STOP)
    // Always-on after boot, no network yet.
    check(Recovery.decide(false, false, false, true, true, true) == Recovery.RETRY_ACCEPTED)
    check(Recovery.decide(false, false, false, true, true, false) == Recovery.STOP)
    // A candidate rejected during preparation leaves the accepted engine live.
    check(Recovery.decide(false, true, true, true, false, false) == Recovery.KEEP_ACTIVE)
    check(Recovery.decide(false, true, true, true, true, true) == Recovery.RETRY_ACCEPTED)

    val retry = RetrySchedule()
    check(retry.reserve(1, 0, 60_000))
    check(retry.reserve(1, 5, 2_000))
    repeat(1000) { check(!retry.reserve(1, 6L + it, 2_000)) }
    check(retry.reserve(2, 1010, 60_000))
    retry.clearDeadline()
    check(retry.reserve(2, 1011, 60_000))
    check(List(7) { retry.nextSeconds() } == listOf(5L, 10L, 20L, 40L, 80L, 160L, 300L))
    repeat(10000) { check(retry.nextSeconds() == 300L) }
    retry.resetBackoff()
    check(retry.nextSeconds() == 5L)
}
