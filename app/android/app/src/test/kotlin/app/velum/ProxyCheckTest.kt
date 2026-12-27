package app.velum

// No Android classes or sockets: ordering between a queued worker, the
// Flutter engine, and a cancellation delivered on the main looper.
fun main() {
    queuedRouteLoss()
    val active = mapOf("id" to 4, "activeProfile" to "ab01ab01ab01ab01")
    val candidate = mapOf("id" to 1L, "request" to "private body")
    check(ProxyCheckRequest.parse(active)?.id == 4L)
    check(ProxyCheckRequest.parse(active + ("activeSource" to "local"))?.source == "local")
    check(ProxyCheckRequest.parse(active + ("activeSource" to "ab01ab01ab01ab01"))?.source != null)
    check(ProxyCheckRequest.parse(candidate)?.body == "private body")
    check(!ProxyCheckRequest.parse(candidate).toString().contains("private body"))
    check(ProxyCheckRequest.cancellation(mapOf("id" to 1L)) == 1L)
    check(ProxyCheckRequest.cancellation(active) == null)
    for (bad in listOf(
        candidate + ("request" to ""), candidate + ("request" to "a".repeat(MAX_SESSION_CHARS + 1)),
        candidate + ("id" to 1.0), active + ("id" to -1), active + candidate, active + ("url" to "x"),
        active + ("activeSource" to "private"), active + ("activeSource" to null),
        active + ("activeProfile" to "bad"), null
    )) check(ProxyCheckRequest.parse(bad) == null)
    val gate = ProbeGate()
    val first = Any()
    val next = Any()
    check(gate.start(first, 0) == null)
    val a = checkNotNull(gate.start(first, 1))
    check(!gate.idle && gate.start(next, 1) == null)
    var calls = 0
    check(gate.watch(a) { calls++ })
    gate.cancel(next, 1)
    gate.cancel(first, 2)
    check(gate.current(a) && calls == 0)
    gate.cancel(first, 1)
    check(calls == 1 && gate.idle && !gate.finish(a))
    val b = checkNotNull(gate.start(next, 1))
    check(b.number > a.number && !gate.watch(a) { error("stale registration") })
    check(!gate.finish(a) && gate.current(b))
    gate.cancel(first)
    check(gate.current(b))
    check(gate.watch(b) { calls += 2 })
    check(gate.watch(b) { calls += 4 })
    gate.cancel()
    gate.cancel()
    check(calls == 5 && !gate.current(b))
    val c = checkNotNull(gate.start(first, 2))
    check(gate.finish(c))
    check(!gate.finish(c) && gate.idle)

    val proof = ProxyProof()
    check(proof.read(0) == null)
    proof.record(1000, 25)
    check(proof.read(999) == null && proof.read(1000) == 25)
    check(proof.read(60999) == 25 && proof.read(61000) == null)
    check(proof.record(1000, 25, now = 60999))
    check(proof.read(61000) == null) { "delayed reply extended verification" }
    check(!proof.record(1000, 25, now = 61000))
    proof.clear()
    check(proof.read(1500) == null)
    for (bad in listOf(-1, 0, 8001)) {
        proof.record(1, bad)
        check(proof.read(1) == null)
    }

    // A check completed on the probe thread. The main looper still has its
    // reply queued when Android reports loss of the selected network.
    val lost = ProxyProof()
    val queuedReply = { lost.record(1100, 40) }
    val queue = ArrayDeque<Runnable>()
    val worker = java.util.concurrent.Executor { queue.addLast(it) }
    lost.record(1000, 30)
    NetworkEvent.LOST.enqueue(worker, null) { } // other network
    NetworkEvent.UPDATED.enqueue(worker, lost) { }
    check(lost.read(1020) == 30)
    NetworkEvent.LOST.enqueue(worker, lost) {
        NetworkEvent.LOST.retrySeconds(true, false) { lost.clear() }
    }
    // The serial VPN worker is still blocked in another DNS lookup.
    check(lost.read(1050) == null) { "lost uplink still verified before worker teardown" }
    check(!queuedReply())
    check(lost.read(1100) == null) { "late probe restored verification" }
    while (queue.isNotEmpty()) queue.removeFirst().run()
    check(lost.lost && !lost.record(1200, 60))
    val replacement = ProxyProof()
    check(replacement.record(1300, 20) && replacement.read(1300) == 20)
}

private fun queuedRouteLoss() {
    val generation = SessionGeneration()
    val reader = generation.advance()
    val proof = ProxyProof()
    var revoked = false
    val route = SocketRoute<ProxyProof> { it.permitsDial(generation, reader, revoked) }
    val worker = java.util.concurrent.Executor { /* teardown queued behind DNS */ }
    fun install(link: ProxyProof) {
        check(route.startOnNetwork(link, { true }, {}, {}, {}, { true }) { true })
    }
    install(proof)
    generation.advance() // a pending switch still needs the old reader
    check(route.protect { true })
    check(!route.protect {
        NetworkEvent.LOST.enqueue(worker, route.target) { route.clear() }
        true
    }) { "accepted a bind after onLost while recovery was queued" }
    check(!route.protect { error("bind on a lost link") })

    val next = ProxyProof()
    install(next)
    check(route.protect { true })
    generation.forget(worker, { error("not executed") }) { _, _ -> }
    generation.advance()
    check(generation.forgotten(reader))
    check(!route.protect { error("bind after disconnect") })
    val fresh = SocketRoute<ProxyProof> { it.permitsDial(generation, generation.current, revoked) }
    check(fresh.startOnNetwork(ProxyProof(), { true }, {}, {}, {}, { true }) { true })
    check(!fresh.protect { revoked = true; true })
    check(!fresh.protect { error("bind after revocation") })
}
