package app.velum

import java.io.EOFException

fun main() {
    val limit = 8 * 1024 * 1024
    fun read(bytes: ByteArray, size: Long = bytes.size.toLong()) =
        ProfileImport.read(bytes.inputStream(), size)

    check(read(byteArrayOf(1)).contentEquals(byteArrayOf(1)))
    // Opaque bytes stay unmodified, even if they are not valid UTF-8.
    val binary = byteArrayOf(0x50, 0x4b, 0, -1)
    check(read(binary).contentEquals(binary))
    val full = ByteArray(limit) { it.toByte() }
    check(read(full).contentEquals(full))
    for (size in listOf(-1L, 0L, limit + 1L, Long.MAX_VALUE)) {
        check(runCatching { read(byteArrayOf(), size) }.exceptionOrNull() is IllegalArgumentException)
    }
    check(runCatching { read(binary, 5) }.exceptionOrNull() is EOFException)
    check(runCatching { read(binary, 3) }.exceptionOrNull() is IllegalArgumentException)
}
