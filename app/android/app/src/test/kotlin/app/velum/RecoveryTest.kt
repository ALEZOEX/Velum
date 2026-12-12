package app.velum

// No Android SDK stubs. Run with scripts/test-android-recovery.sh.
fun main() {
    rejectedStartKeepsRetry()

    val accepted = SessionRequest("old request", "vless://synthetic")
    val candidate = SessionRequest("new request", "vless://candidate")
    check(accepted.fingerprint == "293cdd63f6d4080f")
    check(accepted.fingerprint != candidate.fingerprint)
    check(!accepted.toString().contains(accepted.body))
    val scope = mapOf("chosen" to "UID1:signer")
    requireSameScope(null, scope)
    requireSameScope(scope, scope.toMap())
    check(runCatching { requireSameScope(scope, emptyMap()) }.isFailure)
    check(runCatching { requireSameScope(scope, mapOf("chosen" to "UID2:signer")) }.isFailure)

    val disk = object : SessionStorage {
        var value: String? = accepted.body
        var silentlyFail = false
        override fun read(): String = checkNotNull(value)
        override fun save(body: String) { if (!silentlyFail) value = body }
        override fun clear() { value = null }
    }
    // A failed AtomicFile commit or cancellation during save cannot leave
    // a candidate in storage, including on the very first connection.
    disk.silentlyFail = true
    check(runCatching { candidate.persist(accepted, disk) { true } }.isFailure)
    check(disk.value == accepted.body)
    disk.silentlyFail = false
    check(!candidate.persist(accepted, disk) { disk.value != candidate.body })
    check(disk.value == accepted.body)
    disk.clear()
    check(!candidate.persist(null, disk) { disk.value != candidate.body })
    check(disk.value == null)
    check(candidate.persist(null, disk) { true })
    check(disk.value == candidate.body)

    // Invalid package selection from either a manual or system start must
    // never fall back to a different per-app policy.
    for (automatic in listOf(false, true)) {
        check(Recovery.decide(true, true, true, true, automatic, false) == Recovery.HOLD_SCOPE)
        // The system created the TUN but the post-establish app check failed.
        check(Recovery.decide(true, true, false, false, automatic, false) == Recovery.HOLD_SCOPE)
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

private fun rejectedStartKeepsRetry() {
    val generation = SessionGeneration()
    val retry = RetrySchedule()
    val queued = generation.advance()
    check(retry.reserve(queued, 0, 5_000))

    val operations = mutableSetOf<Long>()
    val denied = runCatching {
        generation.advance { id ->
            operations.add(id)
            check(generation.current == queued)
            throw SecurityException("foreground service denied")
        }
    }
    check(denied.exceptionOrNull() is SecurityException)
    check(generation.current == queued)
    // A missing component can also produce a null result without an exception.
    check(runCatching {
        generation.advance { id ->
            operations.add(id)
            false
        }
    }.isFailure)
    check(generation.current == queued)
    check(!retry.reserve(generation.current, 100, 5_000))

    val accepted = generation.advance { id ->
        check(generation.current == queued)
        operations.add(id)
    }
    check(operations.size == 3)
    check(generation.current == accepted && accepted != queued)
    check(retry.reserve(accepted, 200, 5_000))
}
