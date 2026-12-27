package app.velum

import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.URI
import java.net.URLDecoder

/** Only for links already accepted by mobile/config.go. Never resolve a URI host. */
internal fun tcpPort(raw: String): Int? {
    val uri = URI(raw.substringBefore('#'))
    val port = uri.port.takeIf { it in 1..65535 } ?: return null
    if (uri.host.isNullOrEmpty()) return null
    when (uri.scheme) {
        "http", "https", "socks", "socks5" -> return port
        "ss" -> return port.takeIf { uri.rawUserInfo != null }
        "vless", "vmess", "trojan" -> if (uri.rawUserInfo == null) return null
        else -> return null
    }

    val query = mutableMapOf<String, String>()
    for (field in uri.rawQuery.orEmpty().split('&')) {
        if (field.isEmpty()) continue
        val key = URLDecoder.decode(field.substringBefore('='), "UTF-8")
        val value = URLDecoder.decode(field.substringAfter('=', ""), "UTF-8")
        if (query.put(key, value) != null) return null
    }
    return when (query["type"].orEmpty()) {
        "", "tcp", "ws", "httpupgrade", "grpc", "http", "h2" -> port
        // Match XHTTPProfile.Network, including percent-encoded query keys.
        "xhttp", "splithttp" -> port.takeIf {
            uri.scheme == "vless" && !(query["security"] == "tls" && query["alpn"] == "h3")
        }
        else -> null
    }
}

internal fun remoteAddress(ip: InetAddress): Boolean =
    !ip.isAnyLocalAddress && !ip.isLoopbackAddress && !ip.isLinkLocalAddress &&
        !ip.isMulticastAddress && !ip.isSiteLocalAddress &&
        !(ip.address.size == 16 && (ip.address[0].toInt() and 0xfe) == 0xfc)

internal fun measureTcp(
    ip: InetAddress, port: Int, current: () -> Boolean, bind: (Socket) -> Boolean,
    clock: () -> Long, open: () -> Socket = { Socket(Proxy.NO_PROXY) }
): Int? {
    if (!current()) return null
    val target = InetSocketAddress(ip, port)
    return open().use { socket ->
        // Android creates a Socket's FD lazily. VpnService.protect(Socket)
        // reads it directly. Force creation as Network.bindSocket does,
        // without changing options, choosing a local address or connecting.
        socket.getReuseAddress()
        if (!bind(socket) || !current()) return null
        val start = clock()
        socket.connect(target, 2500)
        val elapsed = clock() - start
        if (current() && elapsed in 0..2500L) elapsed.toInt().coerceAtLeast(1) else null
    }
}
