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
internal class AndroidSession private constructor(val engineBody: String, val apps: SubscriptionScope?) {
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
            if (apps == null) return AndroidSession(body, null)
            require(source.orEmpty().matches(Regex("[0-9a-f]{16}")))
            require(!requireNotNull(uri).trimStart().startsWith("wireguard:", ignoreCase = true))
            return AndroidSession(output.toString(), apps)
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
