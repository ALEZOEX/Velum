package app.velum

import java.io.DataInputStream
import java.io.InputStream

internal object ProfileImport {
    private const val LIMIT = 8 * 1024 * 1024

    // Dart checks UTF-8, document format and the smaller per-format limits.
    fun read(input: InputStream, size: Long): ByteArray = readDocumentBytes(input, size, LIMIT)
}

internal fun readDocumentBytes(input: InputStream, size: Long, limit: Int): ByteArray {
    require(size in 1L..limit.toLong())
    val data = ByteArray(size.toInt())
    DataInputStream(input).readFully(data)
    require(input.read() == -1)
    return data
}
