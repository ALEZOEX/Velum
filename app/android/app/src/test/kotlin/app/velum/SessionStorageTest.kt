package app.velum

import java.io.EOFException
import java.io.IOException
import java.util.concurrent.Executor

private val accepted = SessionRequest("old request", "old")
private val candidate = SessionRequest("new request", "new")

private class MemorySession(var value: String?) : SessionStorage {
    var beforeRead: () -> Unit = {}
    var draft: String? = null
    var write: (String) -> Unit = { draft = it }
    var beforePublish: () -> Unit = {}
    var erase: () -> Unit = { value = null }
    var saves = 0
    var clears = 0
    override fun read(): String? { beforeRead(); return value }
    override fun stage(body: String): String? {
        saves++
        write(body)
        beforeRead()
        return draft
    }
    override fun publish() {
        beforePublish()
        value = checkNotNull(draft)
        draft = null
    }
    override fun discard() { draft = null }
    override fun clear() { clears++; erase(); discard() }
}

// Run with scripts/test-android-recovery.sh. No real files or Android services.
fun main() {
    boundedRead()
    failedReplacement()
    sameUriReplacement()
    publishFailureAndRevocation()
    uncertainWriteFailure()
    retryAfterFailedVerification()
    interveningClear()
    val empty = MemorySession(null)
    check(!candidate.persist(empty) { empty.draft != candidate.body })
    check(empty.value == null)
    check(candidate.persist(empty) { true })
    check(empty.value == candidate.body)
    revokeDuringSave()
    switchAfterCommit()
    disconnectBeforeNewStart()
    failedClearStillReleasesAndReplies()
    overlappingStops()
    disconnectWithoutService()
    removeStoppedWireGuard()
    removeStoppedSource()
}

private fun removeStoppedWireGuard() {
    val old = "wireguard://192.0.2.1:51820/old"
    val replacement = "wireguard://192.0.2.1:51820/new"
    val targets = setOf(SessionIdentity(old).fingerprint)
    val other = SessionIdentity(replacement).fingerprint
    val disk = MemorySession(old)
    val generation = SessionGeneration()
    val id = generation.advance()
    fun remove(state: String = "disconnected", active: String = "") {
        disk.forgetWireGuard(targets, { it }) {
            generation.current == id && canForgetWireGuard(state, active, targets)
        }
    }

    for (state in listOf("connecting", "reconnecting", "disconnecting", "running", "unknown")) {
        check(runCatching { remove(state, targets.single()) }.isFailure)
    }
    check(disk.clears == 0 && disk.value == old)
    disk.value = replacement
    remove("running", other)
    remove()
    check(disk.clears == 0 && disk.value == replacement)
    disk.value = "vless://synthetic"
    remove()
    check(disk.clears == 0)

    disk.value = old
    disk.erase = {}
    check(runCatching { remove() }.isFailure)
    check(disk.value == old)
    disk.erase = { disk.value = null }
    remove()
    remove()
    check(disk.clears == 2 && disk.value == null)

    // Always-on claimed this request between the first check and the read.
    disk.value = old
    disk.beforeRead = { generation.advance() }
    check(runCatching { remove() }.isFailure)
    check(disk.clears == 2 && disk.value == old)
}

private fun boundedRead() {
    val text = "профиль"
    val bytes = text.toByteArray()
    check(readSessionBody(bytes.inputStream(), bytes.size.toLong()) == text)
    check(readSessionBody(bytes.inputStream(), 0) == null)
    check(readSessionBody(bytes.inputStream(), Long.MAX_VALUE) == null)
    check(readSessionBody(byteArrayOf(-1).inputStream(), 1) == null)
    val truncated = runCatching { readSessionBody(bytes.inputStream(), bytes.size + 1L) }
    check(truncated.exceptionOrNull() is EOFException)
}

// Only the source changes. A cancelled replacement must leave the previous
// source on disk for an Always-on restart, even with identical fingerprints.
private fun sameUriReplacement() {
    val uri = "vless://synthetic"
    fun request(source: String) = SessionRequest(
        """{"uri":"$uri","profileSource":"$source"}""", uri, source
    )
    val previous = request("0123456789abcdef")
    val replacement = request("local")
    val disk = MemorySession(previous.body)
    check(!replacement.persist(disk) { disk.draft != replacement.body })
    check(disk.read() == previous.body)
    check(replacement.persist(disk) { true })
    check(disk.read() == replacement.body)
}

private fun failedReplacement() {
    val disk = MemorySession(accepted.body)
    disk.beforeRead = { throw IOException() }
    check(runCatching { candidate.persist(disk) { true } }.isFailure)
    check(disk.saves == 0 && disk.clears == 0 && disk.value == accepted.body)
    disk.beforeRead = {}
    disk.write = { throw IOException() }
    check(runCatching { candidate.persist(disk) { true } }.isFailure)
    disk.write = {} // A silently dropped write must not be published.
    check(runCatching { candidate.persist(disk) { true } }.isFailure)
    check(disk.clears == 0 && disk.value == accepted.body)
    disk.write = { disk.draft = it; throw IOException() }
    check(runCatching { candidate.persist(disk) { true } }.isFailure)
    check(disk.clears == 0 && disk.value == accepted.body && disk.draft == null)
    disk.write = { disk.draft = it }
    check(!candidate.persist(disk) { disk.draft != candidate.body })
    check(disk.value == accepted.body && disk.draft == null)
}

private fun retryAfterFailedVerification() {
    val disk = MemorySession(accepted.body)
    disk.beforeRead = { if (disk.draft != null) throw IOException() }
    check(runCatching { candidate.persist(disk) { true } }.exceptionOrNull() is IOException)
    check(disk.value == accepted.body && disk.draft == null)
    val saves = disk.saves
    repeat(2) { check(accepted.persist(disk) { true }) }
    check(disk.saves == saves)
    disk.clear()
    check(!accepted.persist(disk, { true }) { true })
    check(!accepted.persist(disk) { false })
    check(disk.value == null)
    disk.beforeRead = {}
    repeat(2) { check(accepted.persist(disk) { true }) }
    check(disk.value == accepted.body && disk.saves == saves + 1)
}

private fun interveningClear() {
    val disk = MemorySession(accepted.body)
    check(!candidate.persist(disk) {
        if (disk.draft == candidate.body) disk.clear()
        disk.value != null
    })
    check(disk.value == null && disk.saves == 1)
}

private fun revokeDuringSave() {
    val disk = MemorySession(accepted.body)
    var revoked = false
    // The binder can report revocation before the main thread advances the token.
    disk.write = { disk.draft = it; revoked = true }
    check(!candidate.persist(disk, { revoked }) { true })
    check(disk.value == null && disk.saves == 1)
}

private fun switchAfterCommit() {
    val generation = SessionGeneration()
    val disk = MemorySession(accepted.body)
    val id = generation.advance()
    val committed = candidate.persist(disk) { generation.canConnect(id, false) }
    // A second switch arrives after publication but before the worker exits.
    generation.advance()
    val running = Recovery.keepReader(id, generation, committed, revoked = false)
    check(Recovery.decide(false, true, running, true, false, false) == Recovery.KEEP_ACTIVE)
    check(!Recovery.keepReader(id, generation, accepted = false, revoked = false))
    check(!Recovery.keepReader(id, generation, committed, revoked = true))
    generation.forget(Executor { it.run() }, { disk }) { _, cleared -> check(cleared) }
    generation.advance()
    check(!Recovery.keepReader(id, generation, committed, revoked = false))
}

private fun disconnectBeforeNewStart() {
    val pending = ArrayDeque<Runnable>()
    val worker = Executor { pending.addLast(it) }
    val generation = SessionGeneration()
    val disk = MemorySession(accepted.body)
    val old = generation.advance()
    var tunnel = true
    var stopped = false
    disk.write = {
        disk.draft = it
        generation.forget(worker, { disk }, { tunnel = false }) { id, cleared ->
            check(cleared)
            generation.finishStop(id)
            stopped = generation.current == id
        }
        check(generation.stopping)
    }
    check(!candidate.persist(disk, { generation.forgotten(old) }) { generation.current == old })
    check(disk.value == null && disk.saves == 1)
    val next = generation.advance()
    check(!generation.stopping)
    worker.execute {
        check(!tunnel && disk.value == null && !stopped)
        check(generation.current == next && !generation.forgotten(next))
        // A bad new request has neither an engine nor an old TUN to retry.
        check(Recovery.decide(false, tunnel, false, false, false, false) == Recovery.STOP)
    }
    while (pending.isNotEmpty()) pending.removeFirst().run()
    check(!tunnel && !stopped && generation.current == next)
    disk.write = { disk.draft = it }
    val valid = generation.advance()
    check(candidate.persist(disk, { generation.forgotten(valid) }) { generation.current == valid })
    check(disk.value == candidate.body)
}

private fun failedClearStillReleasesAndReplies() {
    for (mode in listOf("retained", "throws", "unreadable", "deleted")) {
        val disk = MemorySession(accepted.body)
        when (mode) {
            "retained" -> disk.erase = {}
            "throws" -> disk.erase = { throw IOException() }
            "unreadable" -> disk.beforeRead = { throw IOException() }
        }
        val generation = SessionGeneration()
        val active = generation.advance()
        val pending = ArrayDeque<Runnable>()
        var released = false
        var replies = 0
        generation.forget({ pending.addLast(it) }, { disk }, { released = true }) { id, cleared ->
            check(released && generation.stopping && generation.current == id)
            check(cleared == (mode == "deleted"))
            generation.finishStop(id)
            replies++
        }
        check(generation.forgotten(active) && generation.stopping && !released)
        val stopped = generation.current
        check(!generation.canConnect(stopped, false))
        pending.removeFirst().run()
        check(!generation.stopping && released && replies == 1 && disk.clears == 1)
        // A callback captured during cleanup must stay invalid after its completion.
        check(!generation.canConnect(active, false) && !generation.canConnect(stopped, false))
        val fresh = generation.advance()
        check(!generation.canConnect(fresh, true) && generation.canConnect(fresh, false))
    }
}

private fun overlappingStops() {
    val generation = SessionGeneration()
    val pending = ArrayDeque<Runnable>()
    val worker = Executor { pending.addLast(it) }
    repeat(2) {
        generation.forget(worker, { MemorySession(null) }) { id, _ -> generation.finishStop(id) }
    }
    pending.removeFirst().run()
    check(generation.stopping)
    pending.removeFirst().run()
    check(!generation.stopping)
}

private fun disconnectWithoutService() {
    // A previous process saved the request. No service owns a TUN yet.
    for (newConnect in listOf(false, true)) {
        val disk = MemorySession(accepted.body)
        val generation = SessionGeneration()
        val pending = ArrayDeque<Runnable>()
        val worker = Executor { pending.addLast(it) }
        var completion: (() -> Boolean)? = null
        generation.forget(worker, { disk }) { id, cleared ->
            check(cleared && disk.read() == null)
            completion = { generation.finishStop(id) }
        }
        check(generation.stopping && disk.clears == 0 && completion == null)
        if (newConnect) {
            val id = generation.advance()
            worker.execute {
                check(disk.read() == null)
                check(candidate.persist(disk) { generation.canConnect(id, false) })
            }
        }
        while (pending.isNotEmpty()) pending.removeFirst().run()
        // Stop an idle system start, but never a newer explicit connection.
        check(checkNotNull(completion)() == !newConnect)
        check(!generation.stopping && disk.clears == 1)
        check(disk.read() == if (newConnect) candidate.body else null)
    }
}

private fun publishFailureAndRevocation() {
    val disk = MemorySession(accepted.body)
    disk.beforePublish = { throw IOException() }
    check(runCatching { candidate.persist(disk) { true } }.exceptionOrNull() is IOException)
    check(disk.read() == accepted.body && disk.draft == null)
    var revoked = false
    disk.beforePublish = { revoked = true }
    check(!candidate.persist(disk, { revoked }) { true })
    check(disk.read() == null && disk.draft == null)
    disk.clearVerified()
    disk.clearVerified()
}

private fun uncertainWriteFailure() {
    for (before in listOf(null, accepted.body)) {
        for (lateFailure in listOf(false, true)) {
            val disk = MemorySession(before)
            disk.write = {
                if (lateFailure) disk.draft = it
                disk.beforeRead = { throw IOException() }
                throw IOException()
            }
            check(runCatching { candidate.persist(disk) { true } }.exceptionOrNull() is IOException)
            disk.beforeRead = {}
            check(disk.read() == before && disk.clears == 0 && disk.draft == null)
        }
    }
}

private fun removeStoppedSource() {
    val target = "0123456789abcdef"
    val other = "fedcba9876543210"
    fun message(source: String) = """{"source":"$source"}"""
    check(forgetTarget(message(target)) == target)
    check(forgetTarget(message("all")) == "all")
    for (invalid in listOf(
        null, mapOf("source" to target), message("local"), message("ALL"), message(""),
        message(target.uppercase()), message(target + "0"), message(target) + "{}",
        """{"source":"all","source":"$target"}""", """{"source":"all","extra":0}""",
        """{"source":1234567890123456}"""
    )) check(runCatching { forgetTarget(invalid) }.isFailure)

    val gate = SourceGate()
    check(gate.acquire() && !gate.acquire())
    gate.release()
    check(gate.acquire() && !gate.acquire())
    gate.release()

    val uri = "vless://fixture"
    val legacy = """{"uri":"$uri"}"""
    val saved = """{"uri":"$uri","profileSource":"$target","androidAppScope":{"mode":"only","identities":{"test.app":"10123:synthetic"}}}"""
    val disk = MemorySession(saved)
    fun remove(source: String = target) = disk.forgetSource(source) { true }
    check(AndroidSession.parse(checkNotNull(disk.read())).apps?.mode == "only")
    remove(other)
    check(disk.value == saved && disk.clears == 0)
    remove()
    remove()
    check(disk.clears == 1)
    var failedRestore = false
    check(readRestoreRequest(disk::read, { true }) { failedRestore = true } == null && failedRestore)

    for (body in listOf(legacy, """{"uri":"$uri","profileSource":"local"}""")) {
        disk.value = body
        remove()
        check(disk.value == body)
    }
    disk.value = """{"profileSource":"$other","profileSource":"$target"}"""
    check(runCatching { remove() }.isFailure && disk.clears == 1)
    remove("all")
    check(disk.value == null && disk.clears == 2)

    disk.value = saved
    val generation = SessionGeneration()
    val id = generation.advance()
    disk.beforeRead = { generation.advance() }
    check(runCatching { disk.forgetSource(target) { generation.current == id } }.isFailure)
    check(disk.value == saved && disk.clears == 2)
    disk.beforeRead = { throw IOException() }
    check(runCatching { remove() }.isFailure && disk.clears == 2)
    disk.beforeRead = {}
    disk.erase = {}
    check(runCatching { remove() }.isFailure && disk.value == saved)

    val request = SessionRequest(saved, uri, target)
    for (state in listOf("disconnected", "error")) {
        val session = Snapshot(state)
        check(canForgetSource("all", session, false, null, null))
        check(!canForgetSource(target, session, true, null, null))
        check(!canForgetSource(target, session, false, null, request))
        check(!canForgetSource(target, session, false, session, null))
    }
    for (state in listOf("connecting", "disconnecting", "reconnecting", "unknown")) {
        check(!canForgetSource(other, Snapshot(state), false, null, null))
    }
    for (source in listOf(target, other, "local", null)) {
        val accepted = SessionRequest(legacy, uri, source)
        val running = Snapshot("running", identity = accepted.identity)
        check(canForgetSource(target, running, true, running, accepted) == (source == other || source == "local"))
        check(!canForgetSource("all", running, true, running, accepted))
        check(!canForgetSource(target, running, true, running, request))
        check(!canForgetSource(target, running, true, null, accepted))
    }
}
