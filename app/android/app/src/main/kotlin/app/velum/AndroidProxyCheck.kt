package app.velum

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal fun NetworkCapabilities.usableUplink(): Boolean =
    hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
        hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
        !hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
        !hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL) &&
        (Build.VERSION.SDK_INT < 28 || hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED))

/** Runs prospectively on the serial VPN worker, without establishing a TUN.
 * The only name resolved here is the profile's transport host. The remote
 * proxy must resolve the fixed HTTPS destination itself. */
internal object AndroidProxyCheck {
    // A cancelled OEM resolver can ignore interruption. Don't let it consume
    // the real VPN's resolver slot or grow a queue on every tap.
    private val dns = ThreadPoolExecutor(0, 1, 15, TimeUnit.SECONDS, SynchronousQueue())

    fun candidate(
        context: Context, body: String, gate: ProbeGate, job: ProbeGate.Ticket,
        idle: () -> Boolean
    ): Int {
        if (!gate.current(job) || !idle() || !VpnEngine.loaded ||
            !VpnEngine.setup(context.noBackupFilesDir.absolutePath)) return 0
        val session = AndroidSession.parse(body)
        if (session.apps != null) AppScope(context).resolve(session.apps)
        val bytes = session.engineBody.toByteArray()
        val host = VpnEngine.endpoint(bytes)
        if (host.isBlank()) return 0
        // Never find a physical network behind an existing VPN. Use ONLY
        // the app's current default, rechecking it before and after each dial.
        val cm = context.getSystemService(ConnectivityManager::class.java)
        val network = cm.activeNetwork ?: return 0
        val props = cm.getLinkProperties(network) ?: return 0
        val name = props.interfaceName ?: return 0
        val index = NetworkInterface.getByName(name)?.index ?: return 0
        fun current(): Boolean = gate.current(job) && idle() && network == cm.activeNetwork &&
            cm.getNetworkCapabilities(network)?.usableUplink() == true &&
            cm.getLinkProperties(network)?.interfaceName == name &&
            NetworkInterface.getByName(name)?.index == index
        if (index <= 0 || !current()) return 0
        val lookup = dns.submit<InetAddress?> { network.getAllByName(host).firstOrNull() }
        val address = try {
            if (!gate.watch(job) { lookup.cancel(true) }) return 0
            lookup.get(5, TimeUnit.SECONDS)
        } finally {
            lookup.cancel(true)
        } ?: return 0
        if (!remoteAddress(address) || !current()) return 0
        val ip = address.hostAddress ?: return 0
        if (!gate.watch(job) { VpnEngine.stopCheck(job.number) }) return 0
        VpnEngine.probeLink = VpnEngine.ProbeLink(job.number, network, ::current)
        return try {
            val ms = VpnEngine.checkCandidate(job.number, bytes, ip, name, index, props.mtu)
            if (current()) ms else 0
        } finally {
            VpnEngine.probeLink = null
        }
    }
}
