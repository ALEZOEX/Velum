package app.velum

import android.net.Network
import android.net.VpnService
import android.os.ParcelFileDescriptor

/** VPN operations run on the service executor, geodata on a separate worker and protectSocket on dial workers. */
internal object VpnEngine {
    val loaded = try {
        System.loadLibrary("velum")
        true
    } catch (_: UnsatisfiedLinkError) {
        false
    }

    class Route(
        val service: VpnService, val network: Network, val proof: ProxyProof,
        val permitted: () -> Boolean
    )
    val route = SocketRoute<Route> { it.permitted() }

    external fun setup(directory: String): Boolean
    external fun geodata(directory: String, request: ByteArray): String?
    external fun importGeodata(directory: String, request: ByteArray): String?
    /** Raw UTF-8 wg-quick bytes in, canonical numeric host:port or an empty string out. */
    external fun wireGuardEndpoint(config: ByteArray): String
    external fun endpoint(request: ByteArray): String
    external fun prepare(request: ByteArray, ip: String, link: String, index: Int, mtu: Int): Boolean
    external fun checkActive(id: Long): Int
    external fun checkCandidate(id: Long, request: ByteArray, ip: String, link: String, index: Int, mtu: Int): Int
    external fun stopCheck(id: Long)
    external fun closeActive()
    external fun start(fd: Int): Boolean
    external fun routes(): String?
    external fun close(all: Boolean)

    // A disconnected probe must never borrow the live VPN socket protector.
    // Only the serial service worker publishes or withdraws this binding.
    class ProbeLink(val number: Long, val network: Network, val current: () -> Boolean)
    @Volatile var probeLink: ProbeLink? = null

    @JvmStatic
    fun bindProbeSocket(number: Long, fd: Int): Boolean {
        val link = probeLink ?: return false
        return try {
            if (link.number != number || !link.current()) return false
            ParcelFileDescriptor.fromFd(fd).use { link.network.bindSocket(it.fileDescriptor) }
            link === probeLink && link.current()
        } catch (_: Exception) {
            false
        }
    }

    @JvmStatic
    fun protectSocket(fd: Int): Boolean = route.protect { target ->
        if (!target.service.protect(fd)) return@protect false
        try {
            // The socket belongs to Go. The duplicate is ours and is closed here.
            ParcelFileDescriptor.fromFd(fd).use { target.network.bindSocket(it.fileDescriptor) }
            true
        } catch (_: Exception) {
            false
        }
    }
}
