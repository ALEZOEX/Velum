package app.velum

// No Android SDK stubs. Run with scripts/test-android-recovery.sh.
fun main() {
    val generation = SessionGeneration()
    val old = generation.advance()
    val first = generation.stopUri()
    generation.advance()
    check(generation.stopUri(old) == first)
    val previousProcess = SessionGeneration().apply {
        advance()
        advance()
    }
    fun decide(state: String, pending: Boolean, tunnel: Boolean, policy: () -> Boolean?) =
        NotificationStop.decide(state, pending, tunnel, generation, generation.stopUri(), policy)

    val unexpectedRead = { throw AssertionError("Always-on queried before a usable tunnel") }
    for (state in listOf("disconnected", "error")) {
        // A stale notification alone must neither keep an idle service nor erase the last request.
        check(NotificationStop.decide(state, false, false, generation, first, unexpectedRead) ==
            NotificationStop.STOP_IDLE)
        check(decide(state, true, false, unexpectedRead) == NotificationStop.KEEP_STICKY)
    }
    for (state in listOf("connecting", "reconnecting")) {
        check(decide(state, false, false, unexpectedRead) == NotificationStop.KEEP_STICKY)
    }
    check(decide("connecting", false, true, unexpectedRead) == NotificationStop.KEEP_STICKY)
    for (state in listOf("running", "reconnecting")) {
        for (uri in listOf(null, first, previousProcess.stopUri())) {
            check(NotificationStop.decide(state, false, true, generation, uri, unexpectedRead) ==
                NotificationStop.KEEP_STICKY)
        }
        // The policy may change between rendering and receiving the action.
        check(decide(state, false, true) { false } == NotificationStop.END_SESSION)
        check(decide(state, false, true) { true } == NotificationStop.KEEP_STICKY)
        check(decide(state, false, true) { null } == NotificationStop.KEEP_STICKY)
        check(decide(state, false, true) { throw SecurityException() } == NotificationStop.KEEP_STICKY)
        check(decide(state, true, true, unexpectedRead) == NotificationStop.KEEP_STICKY)
    }
    check(NotificationStop.readPolicy { throw IllegalStateException() } == null)
    destroyDuringStop()
}

private fun destroyDuringStop() {
    val generation = SessionGeneration()
    val before = generation.advance()
    check(generation.destroyOwner() && !generation.canConnect(before, false))
    val queue = ArrayDeque<Runnable>()
    var replied = false
    var released = false
    generation.forget({ queue.addLast(it) }, { error("storage unavailable") }, { released = true }) { id, cleared ->
        check(!cleared && released && generation.finishStop(id))
        replied = true
    }
    check(!generation.destroyOwner() && generation.stopping && !released)
    queue.removeFirst().run()
    check(replied && !generation.stopping)
}
