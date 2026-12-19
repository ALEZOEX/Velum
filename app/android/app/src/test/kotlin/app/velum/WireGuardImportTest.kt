package app.velum

import java.io.ByteArrayInputStream

fun main() {
    val profile = "\uFEFF# Тест\r\n[Interface]\r\n"
    val bytes = profile.encodeToByteArray()
    fun read(size: Long = bytes.size.toLong()) =
        WireGuardImport.read(ByteArrayInputStream(bytes), size)
    check(read() == profile)
    for (size in listOf(-1L, 0L, bytes.size - 1L, bytes.size + 1L, 65537L, Long.MAX_VALUE)) {
        check(runCatching { read(size) }.isFailure)
    }
    val max = ByteArray(65536) { 97 }
    check(WireGuardImport.read(ByteArrayInputStream(max), 65536).length == 65536)
    check(runCatching {
        WireGuardImport.read(ByteArrayInputStream(byteArrayOf(0xc3.toByte(), 0x28)), 2)
    }.isFailure)

    val authority = "[2001:db8::1]:51820"
    var received = byteArrayOf()
    check(WireGuardImport.validate(profile) {
        received = it
        check(it.contentEquals(bytes))
        authority
    } == authority)
    check(received.isNotEmpty() && received.all { it == 0.toByte() })

    for (bad in listOf("", "я".repeat(32769), "z".repeat(65537), "\uD800")) {
        var invoked = false
        check(runCatching {
            WireGuardImport.validate(bad) { invoked = true; authority }
        }.isFailure && !invoked)
    }
    for (invalid in listOf("", profile, "host.example:443", "127.0.0.1:42\n")) {
        val result = runCatching { WireGuardImport.validate(profile) { received = it; invalid } }
        check(result.isFailure && !result.exceptionOrNull().toString().contains(profile))
        check(received.all { it == 0.toByte() })
    }
    val wg = "wireguard://[2001:db8::1]:51820/synthetic"
    check(WireGuardImport.permitsScope(wg, "all", 0))
    check(!WireGuardImport.permitsScope(wg, "all", 1))
    for (mode in listOf("only", "except", "invalid")) {
        check(!WireGuardImport.permitsScope(wg, mode, 1))
        check(!WireGuardImport.permitsScope(wg, mode, 0))
        check(WireGuardImport.permitsScope("vless://example.invalid", mode, 1))
    }
}
