package app.velum

import java.io.DataInputStream
import java.io.IOException
import java.io.InputStream
import java.nio.charset.CharacterCodingException
import java.util.UUID
import java.util.concurrent.Executor

/** One non-creating registration per TUN, owned by the service worker. */
internal class TunnelBinding(private val bind: (Int) -> Boolean, private val unbind: () -> Unit) {
    private var registered = false

    fun attach(): Boolean {
        if (registered) return true
        registered = try { bind(0) } catch (_: RuntimeException) { false }
        // Context may allocate a dispatcher even if the request was rejected.
        if (!registered) unregister()
        return registered
    }

    fun detach(): Boolean {
        if (!registered) return true
        registered = false
        return unregister()
    }

    private fun unregister(): Boolean = try {
        unbind()
        true
    } catch (_: RuntimeException) {
        false
    }
}

/** A queued notification action can outlive the tunnel and even its service. */
internal enum class NotificationStop {
    END_SESSION, KEEP_STICKY, STOP_IDLE;

    companion object {
        fun idle(state: String, hasPending: Boolean) =
            !hasPending && (state == "disconnected" || state == "error")

        fun readPolicy(alwaysOn: () -> Boolean?): Boolean? =
            try { alwaysOn() } catch (_: RuntimeException) { null }

        fun decide(
            state: String, hasPending: Boolean, hasTunnel: Boolean,
            generation: SessionGeneration, uri: String?,
            alwaysOn: () -> Boolean?
        ): NotificationStop {
            if (idle(state, hasPending)) return STOP_IDLE
            if (hasPending) return KEEP_STICKY
            // Android can report false before establish(), including for Always-on.
            if (uri != generation.stopUri() || !hasTunnel) return KEEP_STICKY
            if (state != "running" && state != "reconnecting") return KEEP_STICKY
            return if (readPolicy(alwaysOn) == false) END_SESSION else KEEP_STICKY
        }
    }
}

/** Decisions only. The service worker owns the saved request and the TUN. */
internal enum class Recovery {
    HOLD_SCOPE, RETRY_ACCEPTED, KEEP_ACTIVE, STOP;

    companion object {
        // A queued switch may still fail before it replaces an accepted reader.
        // A disconnect or revoke must invalidate even an accepted one.
        fun keepReader(id: Long, generation: SessionGeneration, accepted: Boolean, revoked: Boolean) =
            !revoked && !generation.forgotten(id) && (accepted || generation.current == id)

        fun decide(
            scopeInvalid: Boolean, hasTunnel: Boolean, hasEngine: Boolean,
            hasAccepted: Boolean, automatic: Boolean, retryable: Boolean
        ): Recovery = when {
            scopeInvalid -> if (hasTunnel) HOLD_SCOPE else STOP
            // A failed manual candidate can leave an FD without an engine.
            // Only the last accepted body may be restarted on that descriptor.
            hasAccepted && hasTunnel && !hasEngine -> RETRY_ACCEPTED
            automatic && hasAccepted && (retryable || hasEngine) -> RETRY_ACCEPTED
            hasEngine -> KEEP_ACTIVE
            else -> STOP
        }
    }
}

/** Only the main looper advances the generation. The worker reads it during retries and handoffs. */
internal class SessionGeneration {
    // Android may retain a PendingIntent after process death. The sequence alone can repeat.
    private val process = UUID.randomUUID()
    fun stopUri(id: Long = current) = "velum://stop/$process/$id"

    private var sequence = 0L
    @Volatile private var forgottenThrough = -1L
    @Volatile private var stoppingId = -1L
    @Volatile var current = 0L
        private set

    // Unlike another connection attempt, disconnect/revoke forbids restoring
    // the previous request if it interrupts an in-flight write.
    fun forget(
        worker: Executor, storage: () -> SessionStorage, release: () -> Unit = {},
        done: (Long, Boolean) -> Unit
    ) {
        // Publish the stop only after invalidating both the old request and
        // callbacks that might capture the stop ID itself.
        val id = ++sequence
        forgottenThrough = id
        stoppingId = id
        current = id
        // The same serial worker owns every start. Even if a new start is
        // accepted now, both cleanup steps must precede its first attempt.
        worker.execute {
            val cleared = try {
                storage().clearVerified()
                true
            } catch (_: Exception) {
                false
            } finally {
                release()
            }
            done(id, cleared)
        }
    }

    val stopping get() = stoppingId == current

    // A queued stop owns teardown and its completion must still publish any storage failure.
    fun destroyOwner(): Boolean {
        if (stopping) return false
        advance()
        return true
    }

    fun canConnect(id: Long, revoked: Boolean) = !revoked && current == id && !forgotten(id)

    // Main looper only. A late reply cannot unmask a newer disconnect.
    fun finishStop(id: Long): Boolean {
        if (stoppingId != id) return false
        stoppingId = -1L
        return current == id
    }

    fun forgotten(id: Long) = id <= forgottenThrough

    fun advance(dispatch: (Long) -> Boolean = { true }): Long {
        // Never reuse an operation ID, even if Android rejected the start.
        // Publishing it early would cancel the previous session's queued retry.
        val id = ++sequence
        check(dispatch(id))
        current = id
        return id
    }
}

internal class Snapshot(
    val state: String = "disconnected",
    val error: String = "",
    val identity: SessionIdentity? = null,
    val started: Long = 0,
    val traffic: SessionTraffic? = null,
    val scopeInvalid: Boolean = false,
    val proof: ProxyProof = ProxyProof()
) {
    // onLost invalidates the proof before the worker can detach the reader.
    // Keep a stable replacement so connectReply sees the transition once,
    // even if the worker is still blocked during its second status read.
    private val reconnecting: Snapshot? =
        if (state == "running") Snapshot("reconnecting", identity = identity) else null
    val visible: Snapshot get() = if (reconnecting != null && proof.lost) reconnecting else this
}

// Keep the private request out of generated toString output.
internal class ActiveSession<N : Any, S : Any>(
    val generation: Long, val body: String, val network: N,
    val ip: String, val linkIndex: Int, val snapshot: S,
    val readerGeneration: Long = generation
) {
    // A rejected switch gives probes a fresh operation ID. A queued
    // network loss still targets the reader created before that switch.
    fun retainedBy(id: Long) = ActiveSession(id, body, network, ip, linkIndex, snapshot, readerGeneration)
}

/** Decisions run on the session worker, against the link it still owns. */
internal enum class NetworkEvent {
    AVAILABLE, LOST, UPDATED;

    companion object {
        // A suspended link or captive portal can still match the network
        // request, so Android need not deliver onLost.
        fun capabilities(usable: Boolean) = if (usable) UPDATED else LOST
    }

    fun sessionId(observed: Long, reader: Long?, generation: SessionGeneration): Long {
        // A queued manual request supersedes old retries, but a reader it
        // inherited must still be detached on loss, even if the request fails.
        // Never carry a loss across disconnect or into a newer reader.
        if (this != LOST || reader == null || reader > observed) return observed
        val current = generation.current
        return if (generation.forgotten(reader)) observed else current
    }

    fun retrySeconds(selected: Boolean, reconnecting: Boolean, detach: () -> Unit): Long? {
        if (this == LOST) {
            // A delayed loss of the previous uplink cannot invalidate the
            // replacement, or shorten backoff while no uplink is selected.
            if (!selected) return null
            // The old reader cannot move its protected sockets to another
            // Network. Release the reader, keeping Android's original TUN.
            detach()
            return 0
        }
        // Do not debounce the first chance to leave an outage. Capabilities
        // and link properties can arrive in bursts on a healthy connection.
        if (this == AVAILABLE && reconnecting) return 0
        return 2
    }
}

/** Only the service worker replaces routes. Native dial workers can bind concurrently. */
internal class SocketRoute<T : Any>(private val permitted: (T) -> Boolean = { true }) {
    @Volatile var target: T? = null
        private set

    fun clear() { target = null }

    // Only a paused, still-owned TUN needs an explicit empty uplink.
    // Android may reject the update during revocation. Never block teardown.
    fun stop(retainOwnedTunnel: Boolean, withdraw: () -> Boolean): Boolean {
        clear()
        if (!retainOwnedTunnel) return true
        return try { withdraw() } catch (_: RuntimeException) { false }
    }

    inline fun protect(bind: (T) -> Boolean): Boolean {
        val route = target ?: return false
        // Binder revocation and onLost can race a bind before worker teardown.
        return permitted(route) && bind(route) && permitted(route) && target === route
    }

    fun startOnNetwork(
        next: T, current: () -> Boolean, verifyLink: () -> Unit, verifyApps: () -> Unit,
        closeActive: () -> Unit,
        start: () -> Boolean, publish: () -> Boolean
    ): Boolean {
        if (!current()) return false
        // DNS and preparation may have outlived the candidate link, even
        // when there is no previous reader after an outage.
        verifyLink()
        if (!current()) return false
        // Old dials must fail while Go revokes the active platform. Only
        // after that can the new engine bind sockets, including during Start.
        clear()
        closeActive()
        if (!current()) return false
        // Both native calls can block while Android replaces a selected package.
        verifyApps()
        if (!current()) return false
        target = next
        var accepted = false
        try {
            check(start())
            if (!current()) return false
            verifyApps()
            if (!current()) return false
            // The loss callback queues behind this worker during native start.
            verifyLink()
            if (!current()) return false
            check(publish())
            accepted = current()
            return accepted
        } finally {
            if (!accepted) clear()
        }
    }
}

// Refreshing an existing notification must not abort a handoff or teardown.
// The initial startForeground call still has to succeed.
internal fun updateVpnNotification(post: () -> Unit): Boolean = try {
    post()
    true
} catch (_: RuntimeException) {
    false
}

// Network loss and binder revocation can precede delivery without advancing
// the generation. Read both consent and status on the main looper.
internal fun <S : Any> connectReply(
    accepted: Boolean, error: String, current: () -> Boolean,
    snapshot: () -> S, status: (S) -> String,
    success: (String) -> Unit, failure: (String) -> Unit
): Runnable = Runnable {
    val cancelled = "Подключение отменено."
    if (!accepted) return@Runnable failure(if (current()) error else cancelled)
    // An uplink loss can replace the snapshot while traffic is encoded.
    // Retry once without spinning on the main looper during a network flap.
    repeat(2) {
        if (!current()) return@Runnable failure(cancelled)
        val session = snapshot()
        val result = status(session)
        val unchanged = session === snapshot()
        if (!current()) return@Runnable failure(cancelled)
        if (unchanged) return@Runnable success(result)
    }
    failure("Состояние VPN изменилось. Проверьте подключение.")
}

/** Ignore redundant network callbacks that would postpone a queued retry. */
internal class RetrySchedule {
    private var generation = -1L
    private var dueElapsed = Long.MAX_VALUE
    private var dueUptime = Long.MAX_VALUE
    private var failures = 0

    fun pending(id: Long) = generation == id && dueElapsed != Long.MAX_VALUE

    // Executor delays pause during deep sleep. Keep the deadline in elapsed
    // time and compare the actual queue times in uptime. A wake event (null)
    // can bring a queued check forward, never create one or postpone it.
    fun reserve(id: Long, elapsed: Long, delayMillis: Long?, uptime: Long = elapsed): Long? {
        val remaining = if (pending(id)) (dueElapsed - elapsed).coerceAtLeast(0) else null
        val delay = when {
            remaining == null -> delayMillis ?: return null
            delayMillis == null -> remaining
            else -> minOf(remaining, delayMillis)
        }
        if (remaining != null && dueUptime <= uptime + delay) return null
        generation = id
        dueElapsed = elapsed + delay
        dueUptime = uptime + delay
        return delay
    }

    fun clearDeadline() { dueElapsed = Long.MAX_VALUE }
    fun resetBackoff() { failures = 0 }
    fun nextSeconds(): Long {
        val delay = minOf(300L, 5L shl failures)
        failures = minOf(failures + 1, 6)
        return delay
    }
}

internal const val MAX_SESSION_CHARS = 1_048_576

internal fun readSessionBody(input: InputStream, size: Long): String? {
    // UTF-8 needs at most three bytes per UTF-16 code unit. Bound the
    // allocation before decoding even if the private file was damaged.
    if (size !in 1L..(3L * MAX_SESSION_CHARS)) return null
    val bytes = ByteArray(size.toInt())
    DataInputStream(input).readFully(bytes)
    return try {
        bytes.decodeToString(throwOnInvalidSequence = true).takeIf { it.length <= MAX_SESSION_CHARS }
    } catch (_: CharacterCodingException) {
        null
    }
}

internal interface SessionStorage {
    // Missing or malformed data is replaceable. I/O failures must propagate.
    fun read(): String?
    fun save(body: String)
    fun clear()
}

// A storage failure is not an empty profile picker. Do not expose exception
// text (it may contain private data), modify storage, or retry on a read error.
internal fun readRestoreRequest(
    read: () -> String?, current: () -> Boolean, failure: (String) -> Unit
): String? {
    if (!current()) return null
    val body = try {
        read()
    } catch (_: Exception) {
        if (current()) failure("Не удалось прочитать параметры восстановления VPN.")
        return null
    }
    // A disconnect or a binder revoke may have arrived during I/O.
    if (!current()) return null
    if (body == null) failure("Откройте Velum и выберите профиль.")
    return body
}

// AtomicFile.delete() has no success result. A retained request can be
// picked up by a future Always-on start even if the TUN was released.
internal fun SessionStorage.clearVerified() {
    clear()
    check(read() == null)
}

// Run on the same worker as restore and persist. A stopped app can have a
// private WireGuard request even when it has no service or active tunnel.
internal fun SessionStorage.forgetWireGuard(
    fingerprints: Set<String>, uriOf: (String) -> String, idle: () -> Boolean
) {
    val pattern = Regex("[0-9a-f]{16}")
    require(fingerprints.size in 1..500 && fingerprints.all(pattern::matches))
    check(idle())
    val body = read() ?: return
    val uri = uriOf(body)
    if (!uri.startsWith("wireguard://") || SessionIdentity(uri).fingerprint !in fingerprints) return
    // A restore may have been requested while the read was in progress.
    check(idle())
    clearVerified()
}

internal fun canForgetWireGuard(state: String, active: String, fingerprints: Set<String>) =
    state == "disconnected" || state == "error" ||
        (state == "running" && active.isNotEmpty() && active !in fingerprints)

// Keep both public fields together across handoffs without retaining the
// private request in status. Legacy requests have no proof of ownership.
internal class SessionIdentity(uri: String, profileSource: Any? = null) {
    val source: String? = profileSource?.let {
        require(it is String && (it == "local" || it.matches(Regex("[0-9a-f]{16}"))))
        it
    }
    val fingerprint = java.security.MessageDigest.getInstance("SHA-256")
        .digest(uri.toByteArray()).take(8).joinToString("") { "%02x".format(it) }
}

// Avoid a data class that would print the private body.
internal class SessionRequest(val body: String, uri: String, profileSource: Any? = null) {
    val identity = SessionIdentity(uri, profileSource)

    fun persist(
        disk: SessionStorage,
        forget: () -> Boolean = { false }, current: () -> Boolean
    ): Boolean {
        if (!current() || forget()) return false
        // Even a retry of the accepted request must inspect the file. A
        // failed rollback may have removed it to discard a rejected request.
        // An I/O error must abort replacement before the first write.
        val before = disk.read()
        if (!current() || forget()) return false
        if (before == body) return true
        var written = false
        var committed = false
        try {
            disk.save(body)
            written = true
            check(disk.read() == body)
            committed = current() && !forget()
            return committed
        } finally {
            if (!committed) rollback(disk, before, written, forget)
        }
    }

    private fun rollback(disk: SessionStorage, before: String?, written: Boolean, forget: () -> Boolean) {
        // A late write error may still leave the candidate on disk. A
        // transient verification failure after restoring the old request
        // must not cause us to erase it. Retry only the read, never the write.
        fun matches(expected: String): Boolean? = try {
            disk.read() == expected
        } catch (_: IOException) {
            try { disk.read() == expected } catch (_: Exception) { null }
        } catch (_: Exception) {
            null
        }
        // An atomic save can silently leave the original in place. Never
        // overwrite an intervening clear or a different request.
        val candidate = matches(body)
        if (forget()) {
            disk.clear()
            return
        }
        if (candidate == false) return
        if (before != null) {
            try {
                disk.save(before)
            } catch (_: Exception) {
                // The write may have taken effect. Verify before deleting anything.
            }
            // If save threw and neither read could confirm replacement, the
            // original may still be intact. Never erase it on that evidence.
            val keep = if (!written && candidate == null) matches(body) != true else matches(before) == true
            if (keep && !forget()) return
        }
        disk.clear()
    }
}

internal fun <T> requireSameScope(established: T?, requested: T) {
    require(established == null || established == requested)
}
