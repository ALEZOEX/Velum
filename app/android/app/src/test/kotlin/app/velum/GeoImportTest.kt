package app.velum

import java.io.ByteArrayInputStream
import java.util.Base64

fun main() {
    val bytes = ByteArray(2 * 1024 * 1024) { it.toByte() }
    fun read(size: Long) = GeoImport.read(ByteArrayInputStream(bytes), size)
    check(read(bytes.size.toLong()).contentEquals(bytes))
    for (size in listOf(-1L, 0L, bytes.size - 1L, bytes.size + 1L, Long.MAX_VALUE)) {
        check(runCatching { read(size) }.isFailure)
    }
    check(runCatching { GeoImport.read(ByteArrayInputStream(byteArrayOf(1)), 2) }.isFailure)

    val payload = Base64.getEncoder().encodeToString(bytes)
    val request = """{"id":"geoip:ru","data":"$payload"}"""
    check(GeoImport.request(request).decodeToString() == request)
    val limit = payload.length + 128
    check(GeoImport.request(request.padEnd(limit)).size == limit)
    for (bad in listOf("", "a", request.padEnd(limit + 1), "я".repeat(limit), "\uD800x")) {
        check(runCatching { GeoImport.request(bad) }.isFailure)
    }
}
