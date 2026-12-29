package app.velum

// No Android SDK stubs. Run with scripts/test-android-recovery.sh.
fun main() {
    restoreReadStatus()
    profileSource()
    lostNetworkAndReturn()
    unusableSelectedNetwork()
    availableBeforeLinkReady()
    queuedLossDuringProfileChange()
    failedSwitchKeepsReader()
    failedSwitchDuringRecovery()
    retryAfterSleep()
    publishAfterNativeStart()
    lostLinkDuringRecovery()
    packageChangedDuringHandoff()
    pauseAfterFailedPersistence()
    delayedConnectReply()
    lostDuringConnectReply()
    rejectedStartKeepsRetry()
    bindingFollowsTunnel()

    val accepted = SessionRequest("old request", "vless://synthetic")
    val candidate = SessionRequest("new request", "vless://candidate")
    check(accepted.identity.fingerprint == "293cdd63f6d4080f")
    check(accepted.identity.fingerprint != candidate.identity.fingerprint)
    check(!accepted.toString().contains(accepted.body))
    val scope = mapOf("chosen" to "UID1:signer")
    requireSameScope(null, scope)
    requireSameScope(scope, scope.toMap())
    check(runCatching { requireSameScope(scope, emptyMap()) }.isFailure)
    check(runCatching { requireSameScope(scope, mapOf("chosen" to "UID2:signer")) }.isFailure)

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
    check(retry.reserve(1, 0, 60_000) == 60_000L)
    check(retry.reserve(1, 5, 2_000) == 2_000L)
    repeat(1000) { check(retry.reserve(1, 6L + it, 2_000) == null) }
    check(retry.reserve(2, 1010, 60_000) == 60_000L)
    retry.clearDeadline()
    check(retry.reserve(2, 1011, 60_000) == 60_000L)
    check(List(7) { retry.nextSeconds() } == listOf(5L, 10L, 20L, 40L, 80L, 160L, 300L))
    repeat(10000) { check(retry.nextSeconds() == 300L) }
    retry.resetBackoff()
    check(retry.nextSeconds() == 5L)
}

private fun restoreReadStatus() {
    val errors = mutableListOf<String>()
    fun restore(read: () -> String?) = readRestoreRequest(read, { true }) { errors.add(it) }
    check(restore { "saved" } == "saved" && errors.isEmpty())
    check(restore { null } == null)
    check(errors.single() == "Откройте Velum и выберите профиль.")
    errors.clear()
    check(restore { throw java.io.IOException("private path") } == null)
    check(errors.single() == "Не удалось прочитать параметры восстановления VPN.")

    // A revoke during the read owns both the status and the cleanup.
    val generation = SessionGeneration()
    val id = generation.advance()
    for (outcome in listOf("saved", null, "exception")) {
        var revoked = false
        val body = readRestoreRequest({
            revoked = true
            if (outcome == "exception") throw SecurityException()
            outcome
        }, { generation.canConnect(id, revoked) }) { error("stale failure") }
        check(body == null)
        check(readRestoreRequest({ throw AssertionError("read after revoke") },
            { generation.canConnect(id, revoked) }) { error("stale failure") } == null)
    }
}

private fun profileSource() {
    val uri = "vless://synthetic"
    val token = "0123456789abcdef"
    val accepted = SessionRequest("old request", uri, token)
    val candidate = SessionRequest("new request", uri, "local")
    check(accepted.identity.fingerprint == candidate.identity.fingerprint)
    check(candidate.identity.source == "local")
    check(accepted.identity.source == token)
    check(SessionRequest("legacy", uri).identity.source == null)
    check(SessionRequest("legacy", "wireguard://synthetic").identity.source == null)
    for (invalid in listOf("", "LOCAL", token.uppercase(), token.drop(1), token + "0", uri, 1234567890123456L)) {
        check(runCatching { SessionRequest("invalid", uri, invalid) }.exceptionOrNull() is IllegalArgumentException)
    }
}

private fun retryAfterSleep() {
    for (first in listOf(null, 2_000L)) {
        val retry = RetrySchedule()
        // Both clocks advance while awake. A quick screen toggle does nothing.
        check(retry.reserve(1, 1_000, 300_000) == 300_000L)
        check(retry.reserve(1, 2_000, null) == null)
        // Four minutes asleep, one more second awake. Keep the original deadline.
        check(retry.reserve(1, 243_000, null, uptime = 3_000) == 58_000L)
        check(retry.reserve(1, 244_000, null, uptime = 4_000) == null)
        // A wake cannot claim an old retry for a newly dispatched profile.
        check(!retry.pending(2) && retry.reserve(2, 3_600_000, null, uptime = 5_000) == null)
        check(retry.pending(1))
        // A longer sleep consumes the rest. A burst of callbacks must queue
        // exactly one immediate check, even when a link update arrives first.
        check(retry.reserve(1, 3_600_000, first, uptime = 5_000) == 0L)
        repeat(100) {
            check(retry.reserve(1, 3_600_000L + it, null, uptime = 5_000L + it) == null)
        }
        retry.clearDeadline()
        check(retry.reserve(1, 3_600_200, null, uptime = 5_200) == null)
    }
}

private fun bindingFollowsTunnel() {
    val flags = mutableListOf<Int>()
    var releases = 0
    val binding = TunnelBinding({ flags.add(it) }, { releases++ })
    check(binding.detach() && releases == 0)
    repeat(2) { index ->
        repeat(5) { check(binding.attach()) } // Same descriptor across retries and handover.
        check(flags.size == index + 1 && flags.last() == 0)
        check(binding.detach() && binding.detach())
        check(releases == index + 1)
    }

    // Rejected registration, lost dispatcher, then a fresh successful tunnel.
    var attempts = 0
    var cleanups = 0
    val retry = TunnelBinding({
        when (++attempts) {
            1 -> false
            2 -> throw SecurityException()
            else -> true
        }
    }, {
        if (++cleanups == 2) throw IllegalArgumentException()
    })
    repeat(2) { check(!retry.attach() && retry.detach()) }
    check(retry.attach() && retry.detach())
    check(attempts == 3 && cleanups == 3)
}

private fun rejectedStartKeepsRetry() {
    val generation = SessionGeneration()
    val retry = RetrySchedule()
    val queued = generation.advance()
    check(retry.reserve(queued, 0, 5_000) == 5_000L)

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
    check(retry.reserve(generation.current, 100, 5_000) == null)

    val accepted = generation.advance { id ->
        check(generation.current == queued)
        operations.add(id)
    }
    check(operations.size == 3)
    check(generation.current == accepted && accepted != queued)
    check(retry.reserve(accepted, 200, 5_000) == 5_000L)
    // A delayed wake from the old session cannot consume the new deadline.
    check(!retry.pending(queued) && !generation.canConnect(queued, false))
    check(retry.reserve(queued, 10_000, null, uptime = 300) == null)
    check(retry.reserve(accepted, 10_000, null, uptime = 300) == 0L)
}

private fun failedSwitchKeepsReader() {
    val generation = SessionGeneration()
    val observed = generation.advance()
    val accepted = SessionRequest("old request", "vless://synthetic", "local")
    val original = ActiveSession(observed, accepted.body, "wifi", "192.0.2.1", 1, accepted.identity)
    var active = original
    val retry = RetrySchedule()
    repeat(2) {
        val manual = generation.advance()
        check(!generation.canConnect(active.generation, false))
        check(Recovery.decide(false, true, true, true, false, false) == Recovery.KEEP_ACTIVE)
        active = active.retainedBy(manual)
        check(generation.canConnect(active.generation, false)) { "Retained tunnel cannot check its server" }
        check(!generation.canConnect(original.generation, false))
        check(active.snapshot === accepted.identity && active.body == accepted.body)
        check(active.network == original.network && active.linkIndex == original.linkIndex && active.ip == original.ip)
        check(retry.reserve(manual, 0, 60_000) == 60_000L)
    }

    // Loss queued before both manual switches still belongs to the same reader.
    val lost = NetworkEvent.LOST.sessionId(observed, active.readerGeneration, generation)
    check(generation.canConnect(lost, false) && retry.pending(lost))
    check(retry.reserve(lost, 100, 0) == 0L)
    repeat(2) {
        generation.forget({ /* cleanup queued */ }, { error("unexpected cleanup") }) { _, _ -> }
    }
    generation.advance()
    check(!generation.canConnect(active.generation, false))
    check(!generation.canConnect(NetworkEvent.LOST.sessionId(observed, active.readerGeneration, generation), false))
}

private fun failedSwitchDuringRecovery() {
    // An automatic DNS failure leaves the reader alive. A cold Always-on
    // restore has neither a reader nor a TUN yet. Both have a saved profile.
    for (live in listOf(true, false)) {
        val generation = SessionGeneration()
        val retry = RetrySchedule()
        val initial = generation.advance()
        check(Recovery.decide(false, live, live, true, true, true) == Recovery.RETRY_ACCEPTED)
        check(retry.reserve(initial, 0, retry.nextSeconds() * 1000) == 5_000L)
        repeat(2) {
            val manual = generation.advance()
            check(!retry.pending(manual))
            val action = Recovery.decide(false, live, live, true, automatic = false,
                retryable = false, reconnecting = true)
            check(action == Recovery.RETRY_ACCEPTED) { "Rejected switch changed recovery to $action" }
            check(retry.reserve(manual, 100, retry.nextSeconds() * 1000) != null)
        }
        check(retry.reserve(generation.current, 200, 0) == 0L)
    }
    // A non-retryable failure of the saved request itself still stops a cold restore.
    check(Recovery.decide(false, false, false, true, true, false, reconnecting = true) == Recovery.STOP)
}

private fun queuedLossDuringProfileChange() {
    val generation = SessionGeneration()
    val reader = generation.advance()
    val retry = RetrySchedule()
    check(retry.reserve(reader, 0, 60_000) == 60_000L)
    // The callback queued before a manual connect, but the worker was busy.
    val observed = generation.current
    val manual = generation.advance()
    fun deliver(event: NetworkEvent, active: Long, revoked: Boolean = false) =
        generation.canConnect(event.sessionId(observed, active, generation), revoked)

    check(!deliver(NetworkEvent.AVAILABLE, reader))
    check(!deliver(NetworkEvent.UPDATED, reader))
    check(!deliver(NetworkEvent.LOST, reader, revoked = true))
    check(!deliver(NetworkEvent.LOST, manual))
    val lost = NetworkEvent.LOST.sessionId(observed, reader, generation)
    check(generation.canConnect(lost, false)) { "Lost reader survived a queued profile change" }
    check(!retry.pending(lost)) // The manual request owns the next attempt.
    var running = true
    NetworkEvent.LOST.retrySeconds(true, false) { running = false }
    check(Recovery.decide(false, true, running, true, false, false) == Recovery.RETRY_ACCEPTED)

    generation.forget(java.util.concurrent.Executor { /* cleanup queued */ },
        storage = { error("unexpected cleanup") }) { _, _ -> }
    check(!deliver(NetworkEvent.LOST, reader))
    generation.advance()
    check(!deliver(NetworkEvent.LOST, reader))
}

private fun lostNetworkAndReturn() {
    val retry = RetrySchedule()
    var engine = true
    val detach = {
        check(engine)
        // A failed notification refresh must not abort reader teardown or the next retry.
        check(!updateVpnNotification { throw IllegalStateException("notification service unavailable") })
        engine = false
    }
    check(retry.reserve(1, 0, 60_000) == 60_000L)
    // Loss of an unused network or routine capability changes leave the
    // selected transport intact. A new uplink need not replace a healthy one.
    check(NetworkEvent.LOST.retrySeconds(false, false, detach) == null)
    for (event in listOf(NetworkEvent.AVAILABLE, NetworkEvent.UPDATED)) {
        check(event.retrySeconds(false, false, detach) == 2L)
    }
    check(NetworkEvent.UPDATED.retrySeconds(true, false, detach) == 2L)
    check(engine)
    val lost = NetworkEvent.LOST.retrySeconds(true, false, detach)
    check(!engine && lost == 0L && retry.reserve(1, 10, lost * 1000) == 0L)
    retry.clearDeadline()
    check(retry.reserve(1, 20, retry.nextSeconds() * 1000) == 5_000L)
    val restored = NetworkEvent.AVAILABLE.retrySeconds(false, true, detach)
    check(restored == 0L && retry.reserve(1, 21, restored * 1000) == 0L)
    repeat(1000) {
        val delay = NetworkEvent.UPDATED.retrySeconds(false, true, detach)
        check(delay == 2L && retry.reserve(1, 22L + it, delay * 1000) == null)
    }
    // Duplicate loss of the detached link must not stop another engine.
    check(NetworkEvent.LOST.retrySeconds(false, true, detach) == null)
}

private fun unusableSelectedNetwork() {
    val generation = SessionGeneration()
    val reader = generation.advance()
    val session = Snapshot("running")
    val queue = ArrayDeque<Runnable>()
    val event = NetworkEvent.capabilities(usable = false)
    var detached = false
    event.enqueue({ queue.addLast(it) }, session.proof) {
        check(event.retrySeconds(true, false) { detached = true } == 0L)
    }
    check(!detached && session.visible.state == "reconnecting")
    check(!session.proof.permitsDial(generation, reader, false))
    queue.removeFirst().run()
    check(detached)
    check(NetworkEvent.capabilities(usable = true).retrySeconds(true, false) {
        error("Usable link was detached")
    } == 2L)
}

private fun availableBeforeLinkReady() {
    val generation = SessionGeneration()
    val stale = generation.advance()
    val id = generation.advance()
    val retry = RetrySchedule()
    val route = SocketRoute<String>()
    var now = 0L
    var due = Long.MAX_VALUE
    var linkReady = false
    var publications = 0

    fun schedule(seconds: Long) {
        retry.reserve(id, now, seconds * 1000)?.let { due = now + it }
    }
    fun deliver(event: NetworkEvent, observed: Long = id) {
        val session = event.sessionId(observed, null, generation)
        if (!generation.canConnect(session, false) || !retry.pending(session)) return
        event.retrySeconds(selected = false, reconnecting = true) {
            error("No reader to detach")
        }?.let(::schedule)
    }
    fun attempt() {
        check(now == due && retry.pending(id))
        retry.clearDeadline()
        check(route.startOnNetwork("wifi", current = { generation.canConnect(id, false) },
            verifyLink = { check(linkReady) { "link unavailable" } }, verifyApps = {},
            closeActive = {}, start = { true }, publish = { publications++; true }))
    }

    schedule(retry.nextSeconds())
    now = 100
    deliver(NetworkEvent.AVAILABLE)
    check(runCatching { attempt() }.exceptionOrNull()?.message == "link unavailable")
    check(Recovery.decide(false, true, false, true, true, true) == Recovery.RETRY_ACCEPTED)
    schedule(retry.nextSeconds())
    val backoff = due

    // Link properties arrive after the immediate task already ran and failed.
    now = 150
    linkReady = true
    deliver(NetworkEvent.UPDATED)
    val firstCheck = due
    check(firstCheck in now until backoff)
    while (now < firstCheck) {
        deliver(NetworkEvent.AVAILABLE, stale)
        deliver(NetworkEvent.LOST)
        deliver(NetworkEvent.UPDATED)
        check(due == firstCheck && publications == 0 && !route.protect { true })
        now++
    }
    attempt()
    check(publications == 1 && route.protect { it == "wifi" })
}

private fun publishAfterNativeStart() {
    data class Route(val network: String)
    val route = SocketRoute<Route>()
    val events = mutableListOf<String>()
    fun activate(
        next: Route, cancelAt: Int = -1, startOk: Boolean = true, publishOk: Boolean = true
    ): Boolean {
        events.clear()
        return route.startOnNetwork(next, current = { events.size != cancelAt }, verifyLink = {}, verifyApps = {}, closeActive = {
            events.add("close")
            // Go can still dispatch a dial while the old session is closing.
            check(!route.protect { error("bind during handover") })
        }, start = {
            events.add("start")
            check(route.protect { it === next })
            startOk
        }, publish = {
            events.add("publish")
            publishOk
        })
    }

    val wifi = Route("wifi")
    val cell = Route("cell")
    check(activate(wifi) && events == listOf("close", "start", "publish"))
    check(!activate(cell, cancelAt = 0) && events.isEmpty())
    check(route.protect { it === wifi })
    // Complete an in-flight bind after replacement, including a new profile
    // on the same Android Network. Neither old callback can report success.
    for (next in listOf(cell, cell.copy())) {
        check(!route.protect { activate(next) })
        check(route.protect { it === next })
    }
    for (cancelAt in 1..3) {
        check(!activate(wifi, cancelAt) && events.size == cancelAt)
        check(!route.protect { true })
    }
    check(runCatching { activate(wifi, startOk = false) }.isFailure && events == listOf("close", "start"))
    check(!route.protect { true })
    check(runCatching { activate(wifi, publishOk = false) }.isFailure)
    check(!route.protect { true })
    check(activate(wifi))
    repeat(2) { route.clear() }
    check(!route.protect { true })
}

private fun lostLinkDuringRecovery() {
    // The TUN survived the outage, but its previous reader was detached.
    for (lostBeforeStart in listOf(true, false)) {
        val route = SocketRoute<String>()
        var linkPresent = !lostBeforeStart
        var started = false
        var published = false
        fun restore() = route.startOnNetwork("mobile", current = { true },
            verifyLink = { check(linkPresent) }, verifyApps = {}, closeActive = {},
            start = {
                started = true
                linkPresent = false
                true
            },
            publish = { published = true; true }
        )
        check(runCatching { restore() }.exceptionOrNull() is IllegalStateException)
        check(started == !lostBeforeStart)
        check(!published && !route.protect { true })
    }
}

private fun packageChangedDuringHandoff() {
    val selected = mapOf("chosen" to "UID1:signer")
    for (replacement in listOf(emptyMap(), mapOf("chosen" to "UID2:signer"),
                               mapOf("chosen" to "UID1:other"))) {
        for (duringClose in listOf(true, false)) {
            val route = SocketRoute<String>()
            var installed = selected
            var started = false
            var published = false
            fun verifyApps() = requireSameScope(selected, installed)
            verifyApps()
            val result = runCatching {
                route.startOnNetwork("wifi", current = { true }, verifyLink = {},
                    verifyApps = ::verifyApps,
                    closeActive = { if (duringClose) installed = replacement },
                    start = {
                        started = true
                        installed = replacement
                        true
                    },
                    publish = { published = true; true })
            }
            check(!published) { "Published a route for changed application identities" }
            check(result.exceptionOrNull() is IllegalArgumentException)
            check(started == !duringClose)
            check(!route.protect { true })
        }
    }
}

private fun lostDuringConnectReply() {
    val identity = SessionIdentity("vless://synthetic", "local")
    val session = Snapshot("running", identity = identity, started = 100)
    check(session.proof.record(100, 25))
    val queue = ArrayDeque<Runnable>()
    val replies = mutableListOf<String>()
    connectReply(true, "", current = { true }, snapshot = { session.visible }, status = {
        check(it.identity === identity)
        val encoded = "${it.state}:${it.proof.read(150)}:${it.started}"
        // The network callback invalidates the proof immediately, while
        // worker teardown waits behind another operation.
        if (queue.isEmpty()) NetworkEvent.LOST.enqueue({ task -> queue.addLast(task) }, session.proof) {
            error("Worker should still be queued")
        }
        encoded
    }, success = { replies.add(it) }, failure = { error(it) }).run()
    check(queue.size == 1 && session.proof.lost)
    check(replies == listOf("reconnecting:null:0")) { "Stale connection reply: $replies" }
}

private fun delayedConnectReply() {
    val identity = SessionIdentity("trojan://synthetic@s.invalid:443", "local")
    val retry = Snapshot("reconnecting", "No uplink", identity)
    check(!retry.confirmsRetry(connectReply = false))
    check(!Snapshot("reconnecting").confirmsRetry(connectReply = true))
    check(!Snapshot("reconnecting", identity = identity, scopeInvalid = true)
        .confirmsRetry(connectReply = true))
    check(!Snapshot("running", identity = identity).confirmsRetry(connectReply = true))
    val late = mutableListOf<Boolean>()
    for (persisted in listOf(true, false)) {
        connectReply(persisted, "failed", current = { true }, snapshot = { retry },
            status = { it.confirmsRetry(connectReply = true).toString() },
            success = { late.add(it.toBooleanStrict()) }, failure = { late.add(false) }).run()
    }
    check(late == listOf(true, false))
    val generation = SessionGeneration()
    val id = generation.advance()
    var revoked = false
    var state = "running"
    val replies = mutableListOf<String>()
    fun queued(accepted: Boolean = true, duringStatus: () -> Unit = {}) = connectReply(
        accepted, "invalid", current = { generation.canConnect(id, revoked) },
        snapshot = { state }, status = { it.also { duringStatus() } },
        success = { replies.add(it) }, failure = { replies.add("error:$it") }
    )
    queued().run()
    queued(false).run()
    check(replies == listOf("running", "error:invalid"))

    // The session worker can detach a lost network before the main looper
    // returns the connection result, without changing the generation.
    val lost = queued()
    state = "reconnecting"
    lost.run()
    check(replies.last() == "reconnecting")

    // A worker can lose the uplink while the main looper encodes traffic.
    // The generation stays current, but the encoded running state is stale.
    state = "running"
    queued { state = "reconnecting" }.run()
    check(replies.last() == "reconnecting")

    var encodings = 0
    queued {
        encodings++
        state = if (state == "running") "reconnecting" else "running"
    }.run()
    check(encodings == 2 && replies.last().startsWith("error:"))

    // Binder notification precedes the posted onRevoke cleanup.
    state = "running"
    val revokedBeforeDelivery = queued { error("Do not read a revoked session") }
    val replaced = queued()
    queued { revoked = true }.run()
    check(replies.last() == "error:Подключение отменено.")
    revokedBeforeDelivery.run()
    check(replies.last() == "error:Подключение отменено.")
    generation.advance()
    revoked = false
    replaced.run()
    check(replies.size == 8 && replies.last() == "error:Подключение отменено.")
}

private fun pauseAfterFailedPersistence() {
    val route = SocketRoute<String>()
    var underlying = listOf("mobile")
    val disk = object : SessionStorage {
        override fun read(): String = throw java.io.IOException("storage unavailable")
        override fun stage(body: String): String? = error("unexpected write")
        override fun publish() = error("unexpected publish")
        override fun discard() = error("unexpected discard")
        override fun clear() = error("unexpected clear")
    }
    check(route.startOnNetwork("wifi", { true }, {}, {}, {}, { true }) {
        underlying = listOf("wifi")
        true
    })
    val request = SessionRequest("accepted", "wireguard://synthetic")
    try {
        request.persist(disk) { true }
        error("expected storage failure")
    } catch (_: java.io.IOException) {
        check(route.stop(retainOwnedTunnel = true) {
            check(!route.protect { true })
            underlying = emptyList()
            true
        })
    }
    check(!route.protect { true })
    check(underlying.isEmpty()) { "Paused tunnel still advertises $underlying" }

    // A retry on the same TUN republishes its selected network.
    check(route.startOnNetwork("wifi", { true }, {}, {}, {}, { true }) {
        underlying = listOf("wifi")
        true
    })
    check(route.protect { it == "wifi" } && underlying == listOf("wifi"))
    check(route.stop(retainOwnedTunnel = false) { error("updated a released or foreign TUN") })
    check(!route.protect { true })
    check(!route.stop(true) { false })
    check(!route.stop(true) { throw SecurityException("revoked") })
}
