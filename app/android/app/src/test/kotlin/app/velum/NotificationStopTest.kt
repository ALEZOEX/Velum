package app.velum

// No Android SDK stubs. Run with scripts/test-android-recovery.sh.
fun main() {
    val unexpectedRead = { throw AssertionError("Always-on queried before a usable tunnel") }
    for (state in listOf("disconnected", "error")) {
        // A stale notification alone must neither keep an idle service nor erase the last request.
        check(NotificationStop.decide(state, false, false, unexpectedRead) == NotificationStop.STOP_IDLE)
        check(NotificationStop.decide(state, true, false, unexpectedRead) == NotificationStop.KEEP_STICKY)
    }
    for (state in listOf("connecting", "reconnecting")) {
        check(NotificationStop.decide(state, false, false, unexpectedRead) == NotificationStop.KEEP_STICKY)
    }
    check(NotificationStop.decide("connecting", false, true, unexpectedRead) == NotificationStop.KEEP_STICKY)
    for (state in listOf("running", "reconnecting")) {
        // The policy may change between rendering and receiving the action.
        check(NotificationStop.decide(state, false, true) { false } == NotificationStop.END_SESSION)
        check(NotificationStop.decide(state, false, true) { true } == NotificationStop.KEEP_STICKY)
        check(NotificationStop.decide(state, false, true) { null } == NotificationStop.KEEP_STICKY)
        check(NotificationStop.decide(state, false, true) { throw SecurityException() } == NotificationStop.KEEP_STICKY)
        check(NotificationStop.decide(state, true, true, unexpectedRead) == NotificationStop.KEEP_STICKY)
    }
}
