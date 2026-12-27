package app.velum

import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketAddress
import java.net.SocketTimeoutException

// Host JVM only. No DNS, TCP or Android runtime.
fun main() {
    val server = "vless://00000000-0000-4000-8000-000000000001@example.invalid:8443"
    check(tcpPort("$server#bad%") == 8443)
    check(tcpPort("$server?type=xhttp&security=reality&host=other.invalid:80") == 8443)
    check(tcpPort("$server?type=xhttp&security=tls&alpn=h3%2Ch2") == 8443)
    check(tcpPort("$server?type=splithttp&security=tls&%61lpn=h%33") == null)
    check(tcpPort("$server?type=tcp&type=xhttp") == null)
    check(tcpPort("$server?type=quic") == null)
    check(tcpPort("trojan://user@[2001:db8::1]:443?type=ws") == 443)
    for (scheme in listOf("wireguard", "hysteria2", "hy2", "unknown")) {
        check(tcpPort(server.replace("vless", scheme)) == null)
    }
    check(tcpPort("vmess://YWJjZA==") == null)
    check(tcpPort("ss://example.invalid:443") == null)
    check(tcpPort("https://example.invalid:65536") == null)

    val ip = InetAddress.getByAddress(byteArrayOf(192.toByte(), 0, 2, 1))
    check(remoteAddress(ip))
    check(!remoteAddress(InetAddress.getLoopbackAddress()))
    check(!remoteAddress(InetAddress.getByAddress(byteArrayOf(10, 0, 0, 1))))
    check(!remoteAddress(InetAddress.getByAddress(ByteArray(16).apply { this[0] = 0xfd.toByte() })))

    var live = true
    var bound = false
    var initialized: Socket? = null
    var openError = false
    var time = 7L
    var connects = 0
    var closed = 0
    var onConnect: () -> Unit = { time += 12 }
    fun ping(bind: () -> Boolean) = measureTcp(ip, 8443, { live }, { socket ->
        check(initialized === socket) { "Android protect must receive an initialized descriptor" }
        time += 100
        bind().also { bound = it }
    }, { time }) {
        object : Socket() {
            override fun getReuseAddress(): Boolean {
                if (openError) throw java.net.SocketException("Unavailable")
                initialized = this
                return false
            }
            override fun connect(endpoint: SocketAddress, timeout: Int) {
                check(bound && timeout == 2500 && endpoint == InetSocketAddress(ip, 8443))
                connects++
                onConnect()
            }
            override fun close() {
                super.close()
                closed++
            }
        }
    }
    check(ping { false } == null && connects == 0 && closed == 1)
    check(ping { live = false; true } == null && connects == 0 && closed == 2)
    check(ping { true } == null && closed == 2)
    live = true
    check(ping { true } == 12 && connects == 1 && closed == 3)
    onConnect = { throw SocketTimeoutException() }
    check(runCatching { ping { true } }.exceptionOrNull() is SocketTimeoutException && closed == 4)
    onConnect = { live = false }
    check(ping { true } == null && connects == 3 && closed == 5)
    live = true
    openError = true
    check(runCatching { ping { error("bind after socket creation failed") } }
        .exceptionOrNull() is java.net.SocketException)
    check(connects == 3 && closed == 6)
}
