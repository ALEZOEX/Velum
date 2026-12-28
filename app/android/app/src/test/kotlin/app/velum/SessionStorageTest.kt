package app.velum

import java.io.EOFException
import java.io.IOException
import java.util.concurrent.Executor

private val accepted = SessionRequest("old request", "old")
private val candidate = SessionRequest("new request", "new")

private class MemorySession(var value: String?) : SessionStorage {
    var beforeRead: () -> Unit = {}
    var write: (String) -> Unit = { value = it }
    var erase: () -> Unit = { value = null }
    var saves = 0
    var clears = 0
    override fun read(): String? { beforeRead(); return value }
    override fun save(body: String) { saves++; write(body) }
    override fun clear() { clears++; erase() }
}

// Run with scripts/test-android-recovery.sh. No real files or Android services.
fun main() {
    boundedRead()
    failedReplacement()
    sameUriReplacement()
    transientRollbackReadFailure()
    uncertainWriteFailure()
    retryAfterFailedRollback()
    interveningClear()
    val empty = MemorySession(null)
    check(!candidate.persist(empty) { empty.value != candidate.body })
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
    check(!replacement.persist(disk) { disk.value != replacement.body })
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
    disk.write = {} // AtomicFile.finishWrite() can silently retain the original.
    check(runCatching { candidate.persist(disk) { true } }.isFailure)
    check(disk.clears == 0 && disk.value == accepted.body)
    // Both the attempted commit and the rollback may report a late error.
    disk.write = { disk.value = it; throw IOException() }
    check(runCatching { candidate.persist(disk) { true } }.isFailure)
    check(disk.clears == 0 && disk.value == accepted.body)
    disk.write = { disk.value = it }
    check(!candidate.persist(disk) { disk.value != candidate.body })
    check(disk.value == accepted.body)
    // If even rollback fails, never leave the cancelled candidate as a restore.
    disk.write = { if (it == candidate.body) disk.value = it }
    check(!candidate.persist(disk) { disk.value != candidate.body })
    check(disk.value == null)
}

private fun retryAfterFailedRollback() {
    val disk = MemorySession(accepted.body)
    // The candidate was written, verification failed, and the old file
    // could not be restored. Recovery will retry the accepted profile.
    var failedRead = false
    disk.beforeRead = {
        if (disk.value == candidate.body && !failedRead) {
            failedRead = true
            throw IOException()
        }
    }
    disk.write = { if (it == candidate.body) disk.value = it }
    check(runCatching { candidate.persist(disk) { true } }.exceptionOrNull() is IOException)
    check(disk.value == null)
    check(runCatching { accepted.persist(disk) { true } }.isFailure)
    disk.write = { disk.value = it }
    check(!accepted.persist(disk, { true }) { true })
    check(!accepted.persist(disk) { false })
    check(disk.value == null)
    val saves = disk.saves
    repeat(2) { check(accepted.persist(disk) { true }) }
    check(disk.value == accepted.body && disk.saves == saves + 1)
}

private fun interveningClear() {
    val disk = MemorySession(accepted.body)
    check(!candidate.persist(disk) {
        if (disk.value == candidate.body) disk.clear()
        disk.value != null
    })
    check(disk.value == null && disk.saves == 1)
}

private fun revokeDuringSave() {
    val disk = MemorySession(accepted.body)
    var revoked = false
    // The binder can report revocation before the main thread advances the token.
    disk.write = { disk.value = it; revoked = true }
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
        disk.value = it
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
    disk.write = { disk.value = it }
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

private fun transientRollbackReadFailure() {
    for (lateWriteFailure in listOf(true, false)) {
        val disk = MemorySession(accepted.body)
        var transientFailure = false
        disk.write = {
            disk.value = it
            if (lateWriteFailure && it == candidate.body) {
                transientFailure = true
                throw IOException()
            }
            if (!lateWriteFailure && it == accepted.body) transientFailure = true
        }
        disk.beforeRead = {
            if (transientFailure) {
                transientFailure = false
                throw IOException()
            }
        }
        val result = runCatching { candidate.persist(disk) { disk.value != candidate.body } }
        if (lateWriteFailure) check(result.exceptionOrNull() is IOException)
        else check(!result.getOrThrow())
        check(disk.read() == accepted.body && disk.clears == 0)
    }
}

private fun uncertainWriteFailure() {
    for (lateFailure in listOf(false, true)) {
        val disk = MemorySession(accepted.body)
        disk.write = {
            if (lateFailure) disk.value = it
            disk.beforeRead = { throw IOException() }
            throw IOException()
        }
        check(runCatching { candidate.persist(disk) { true } }.exceptionOrNull() is IOException)
        disk.beforeRead = {}
        check(disk.read() == accepted.body && disk.clears == 0)
    }
    // If reads recover and rollback left the rejected request, discard it.
    val retained = MemorySession(accepted.body)
    retained.write = {
        if (it == candidate.body) {
            retained.value = it
            retained.beforeRead = { throw IOException() }
        } else retained.beforeRead = {}
        throw IOException()
    }
    check(runCatching { candidate.persist(retained) { true } }.exceptionOrNull() is IOException)
    check(retained.value == null)
    val empty = MemorySession(null)
    empty.write = {
        empty.value = it
        empty.beforeRead = { throw IOException() }
        throw IOException()
    }
    check(runCatching { candidate.persist(empty) { true } }.exceptionOrNull() is IOException)
    check(empty.value == null)
}
