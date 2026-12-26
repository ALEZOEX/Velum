package app.velum

import java.io.DataInputStream
import java.io.InputStream

internal object GeoImport {
    private const val LIMIT = 2 * 1024 * 1024
    // Standard padded base64 plus the JSON envelope, as in geodata.MaxImportRequest.
    const val MAX_ENVELOPE = ((LIMIT + 2) / 3) * 4 + 128

    fun read(input: InputStream, size: Long): ByteArray {
        require(size in 1L..LIMIT.toLong())
        val data = ByteArray(size.toInt())
        DataInputStream(input).readFully(data)
        require(input.read() == -1)
        return data
    }

    fun request(body: String): ByteArray {
        // IDs and base64 are ASCII. Bound the encoded length before allocating.
        require(body.length in 2..MAX_ENVELOPE && body.all { it.code < 128 })
        return body.toByteArray(Charsets.US_ASCII)
    }
}
