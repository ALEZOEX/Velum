package app.velum

import android.util.JsonReader
import android.util.JsonToken
import android.util.JsonWriter
import java.io.StringReader
import java.io.StringWriter

/** Local package identities never belong to engine requests or diagnostics. */
internal class SubscriptionScope private constructor(val mode: String, val identities: Map<String, String>) {
    companion object {
        // "all" on the validation channel means remove the override and check
        // the saved global choice. It is never a valid inline override.
        fun validation(args: Any?): SubscriptionScope? {
            require(args is Map<*, *> && args.keys == setOf("mode", "identities"))
            val mode = args["mode"] as String
            val ids = args["identities"] as Map<*, *>
            if (mode == "all" && ids.isEmpty()) return null
            require(mode == "only" || mode == "except")
            require(ids.size in 1..128)
            return SubscriptionScope(mode, ids.entries.associate {
                val name = it.key as String
                val id = it.value as String
                require(name.isNotBlank() && id.isNotBlank())
                name to id
            })
        }
    }
}

private const val LOCAL_SCOPE = "androidAppScope"

// Read before JSONObject can collapse duplicate fields. Reject malformed or
// shadowed overrides rather than falling back to the device-wide policy.
internal class AndroidSession private constructor(
    val engineBody: String, val apps: SubscriptionScope?, val source: String?
) {
    companion object {
        fun parse(body: String): AndroidSession {
            require(body.length in 1..MAX_SESSION_CHARS)
            var apps: SubscriptionScope? = null
            var source: String? = null
            var uri: String? = null
            val output = StringWriter()
            JsonReader(StringReader(body)).use { reader ->
                JsonWriter(output).use { writer ->
                    writer.beginObject()
                    reader.fields { key ->
                        when {
                            key.equals(LOCAL_SCOPE, true) -> {
                                require(key == LOCAL_SCOPE)
                                apps = reader.selection()
                            }
                            key.equals("profileSource", true) || key.equals("uri", true) -> {
                                require(key == "profileSource" || key == "uri")
                                val value = reader.string()
                                if (key == "uri") uri = value else source = value
                                writer.name(key).value(value)
                            }
                            else -> reader.copyField(writer, key, 0)
                        }
                    }
                    writer.endObject()
                }
                require(reader.peek() == JsonToken.END_DOCUMENT)
            }
            if (apps == null) return AndroidSession(body, null, source)
            require(source.orEmpty().matches(Regex("[0-9a-f]{16}")))
            require(!requireNotNull(uri).trimStart().startsWith("wireguard:", ignoreCase = true))
            return AndroidSession(output.toString(), apps, source)
        }

        private fun JsonReader.string(): String {
            require(peek() == JsonToken.STRING)
            return nextString()
        }

        private inline fun JsonReader.fields(visit: (String) -> Unit) {
            val names = mutableSetOf<String>()
            beginObject()
            while (hasNext()) {
                val name = nextName()
                require(names.add(name))
                visit(name)
            }
            endObject()
        }

        private fun JsonReader.selection(): SubscriptionScope {
            var mode: String? = null
            val ids = mutableMapOf<String, String>()
            fields { name ->
                when (name) {
                    "mode" -> mode = string()
                    "identities" -> fields {
                        require(ids.size < 128)
                        ids[it] = string()
                    }
                    else -> error("invalid scope")
                }
            }
            return requireNotNull(SubscriptionScope.validation(mapOf("mode" to mode, "identities" to ids)))
        }

        private fun JsonReader.copyField(writer: JsonWriter, name: String, depth: Int) {
            require(!name.equals(LOCAL_SCOPE, true))
            writer.name(name)
            copyValue(writer, depth)
        }

        private fun JsonReader.copyValue(writer: JsonWriter, depth: Int) {
            require(depth <= 32)
            when (peek()) {
                JsonToken.BEGIN_OBJECT -> {
                    writer.beginObject()
                    fields { copyField(writer, it, depth + 1) }
                    writer.endObject()
                }
                JsonToken.BEGIN_ARRAY -> {
                    beginArray()
                    writer.beginArray()
                    while (hasNext()) copyValue(writer, depth + 1)
                    endArray()
                    writer.endArray()
                }
                JsonToken.STRING -> writer.value(nextString())
                JsonToken.BOOLEAN -> writer.value(nextBoolean())
                JsonToken.NUMBER -> writer.value(nextString().toBigDecimal())
                JsonToken.NULL -> { nextNull(); writer.nullValue() }
                else -> error("invalid request")
            }
        }
    }
}

// A manual replacement can fail before the live reader changes. Check the
// policy actually owning the TUN independently, even on a malformed request.
internal fun <T : Any> invalidTunnelScope(
    checkingApps: Boolean, manual: Boolean, replaced: Boolean, established: T?,
    accepted: String?, resolve: (String) -> T
): Boolean {
    if (!manual || replaced || accepted == null) return checkingApps
    // A cold Always-on restore may still be waiting for its first uplink.
    // Retry that request under its own validation, never the rejected one.
    if (established == null) return false
    return try {
        resolve(accepted) != established
    } catch (_: Exception) {
        true
    }
}

// The permission prompt and source removal span main-looper callbacks.
// Share this gate across Activity instances, including during recreation.
internal class SourceGate {
    private var busy = false
    fun acquire(): Boolean {
        if (busy) return false
        busy = true
        return true
    }

    fun release() { busy = false }
}

internal fun forgetTarget(args: Any?): String {
    require(args is String && args.length in 1..128)
    JsonReader(StringReader(args)).use { reader ->
        reader.beginObject()
        require(reader.nextName() == "source" && reader.peek() == JsonToken.STRING)
        val target = reader.nextString()
        require(target == "all" || target.matches(Regex("[0-9a-f]{16}")))
        reader.endObject()
        require(reader.peek() == JsonToken.END_DOCUMENT)
        return target
    }
}

// Inspect both the current reader and the request used by scheduled retries.
// A retained TUN without a known owner is not safe to edit.
internal fun canForgetSource(
    target: String, session: Snapshot, hasTunnel: Boolean, active: Snapshot?, desired: SessionRequest?
): Boolean = when (session.state) {
    "disconnected", "error" -> !hasTunnel && active == null && desired == null
    "running" -> target != "all" && hasTunnel && active === session &&
        session.identity != null && session.identity === desired?.identity &&
        session.identity.source != null && session.identity.source != target
    else -> false
}

// The same serial worker owns restore, persist and verification. A system
// start queued during clear can only read the file after this operation.
internal fun SessionStorage.forgetSource(target: String, current: () -> Boolean) {
    check(current())
    if (target != "all") {
        val source = read()?.let { AndroidSession.parse(it).source }
        check(current())
        if (source != target) return
    }
    clearVerified()
    check(current())
}
