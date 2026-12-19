package app.velum

import java.io.DataInputStream
import java.io.InputStream

/** No profile contents in a filename, an exception message or a diagnostic. */
internal object WireGuardImport {
    private const val LIMIT = 64 * 1024
    // JSON can encode one control character as a six-character escape.
    const val MAX_ENVELOPE = 6 * LIMIT + 32

    fun read(input: InputStream, size: Long): String {
        require(size in 1L..LIMIT.toLong())
        val data = ByteArray(size.toInt())
        try {
            DataInputStream(input).readFully(data)
            require(input.read() == -1)
            return data.decodeToString(throwOnInvalidSequence = true)
        } finally {
            data.fill(0)
        }
    }

    fun validate(value: String, inspect: (ByteArray) -> String): String {
        require(value.length in 1..LIMIT)
        val data = value.encodeToByteArray(throwOnInvalidSequence = true)
        try {
            require(data.size <= LIMIT)
            val endpoint = inspect(data)
            // Go validates the address, keys and port. Never echo the
            // original request to the method channel as a diagnostic.
            require(endpoint.length in 3..64 && endpoint.all { it in "0123456789abcdef:.[]" })
            return endpoint
        } finally {
            data.fill(0)
        }
    }

    fun permitsScope(uri: String, mode: String, identityCount: Int): Boolean =
        !uri.startsWith("wireguard://") || (mode == "all" && identityCount == 0)
}
