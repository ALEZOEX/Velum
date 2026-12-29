package app.velum

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.ServiceConnection
import android.net.ConnectivityManager
import android.net.InetAddresses
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.TrafficStats
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.JsonReader
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.StringReader
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * One owner and one executor per application process, including service
 * recreation. All FD changes, DNS answers and shutdown run in order.
 * Status is an immutable snapshot, never blocked behind resolver I/O.
 */
class VelumVpnService : VpnService() {
    private data class Command(val generation: Long, val request: String, val reply: MethodChannel.Result)

    companion object {
        private const val CHANNEL = "velum-vpn"
        private const val CONNECT = "app.velum.CONNECT"
        private const val STOP = "app.velum.STOP"
        private const val ID = 27841
        private const val TUN_ADDRESS = "172.28.0.1"
        private const val TUN_PREFIX = 30
        private val main = Handler(Looper.getMainLooper())
        private val worker = ScheduledThreadPoolExecutor(1).apply { removeOnCancelPolicy = true }
        // Android DNS may ignore interruption. Bound both wait time and the
        // number of outstanding lookups, including after service recreation.
        private val resolver = ThreadPoolExecutor(
            0, 1, 15, TimeUnit.SECONDS, SynchronousQueue()
        )
        private val generation = SessionGeneration()
        private val events = ArrayDeque<JSONObject>()
        @Volatile private var owner: VelumVpnService? = null
        @Volatile private var snapshot = Snapshot()
        @Volatile private var pending: Command? = null // main looper writes

        // A binder revoke can precede the main-looper callback. Both it and
        // a queued disconnect invalidate the old profile before any slow I/O.
        private fun visibleSession() = if (owner?.revokePending == true || generation.stopping) {
            Snapshot("disconnecting")
        } else snapshot.visible

        fun status(): String = encodeStatus(visibleSession())

        fun readyForUpdate(): Boolean = checks.idle && pending == null && owner?.tunnel == null &&
            owner?.active == null && visibleSession().state == "disconnected"

        private fun encodeStatus(current: Snapshot, connectReply: Boolean = false): String {
            val now = SystemClock.elapsedRealtime()
            return JSONObject().apply {
                put("state", current.state)
                put("error", current.error)
                put("mode", "tun")
                if (current.confirmsRetry(connectReply)) put("requestCommitted", true)
                if (current.scopeInvalid) put("scopeInvalid", true)
                put("tunAllowed", true)
                put("serviceMode", "android")
                val latency = if (current.state == "running" && owner?.active?.snapshot === current &&
                    visibleSession() === current) current.proof.read(now) else null
                put("verified", latency != null)
                if (latency != null) put("latencyMs", latency)
                put("activeProfile", current.identity?.fingerprint.orEmpty())
                current.identity?.source?.let { put("activeSource", it) }
                put("uptimeSeconds", if (current.started == 0L) 0 else (now - current.started) / 1000)
                current.traffic?.let { meter ->
                    meter.reading(now)?.let { sample ->
                        val traffic = JSONObject().put("source", meter.source).put("bytes", sample.bytes)
                        sample.rates?.let { rates ->
                            traffic.put("downloadRate", rates.download).put("uploadRate", rates.upload)
                        }
                        put("traffic", traffic)
                    }
                    // Status also runs on the main looper. Sample off-thread,
                    // only while the UI is polling and this profile is active.
                    worker.execute {
                        if (snapshot === current) meter.update(SystemClock.elapsedRealtime())
                    }
                }
            }.toString()
        }

        fun logs(): String = synchronized(events) {
            JSONObject().put("entries", JSONArray(events.toList())).toString()
        }

        private val probes = ThreadPoolExecutor(0, 1, 15, TimeUnit.SECONDS, SynchronousQueue())
        private val checks = ProbeGate()

        fun cancelCheck(channel: Any, id: Long? = null) = checks.cancel(channel, id)

        internal fun proxyCheck(
            context: Context, channel: Any, request: ProxyCheckRequest,
            reply: (Int?, String) -> Unit
        ) {
            val service = owner
            val session = service?.active
            val captured = visibleSession()
            val generationId = generation.current
            val body = request.body
            fun current(): Boolean {
                if (generation.current != generationId || generation.stopping ||
                    pending != null || owner !== service || visibleSession() !== captured) return false
                if (body != null) return service == null &&
                    (captured.state == "disconnected" || captured.state == "error")
                return !captured.proof.lost && service != null && session != null && service.canConnect(generationId) &&
                    service.active === session && session.snapshot === captured && captured.state == "running" &&
                    captured.identity?.fingerprint == request.profile && captured.identity?.source == request.source
            }
            if (!current()) return reply(null, "unavailable")
            val job = checks.start(channel, request.id) ?: return reply(null, "unavailable")
            if (body == null) captured.proof.clear()
            // Prospective checks and VPN preparation share one worker. Active
            // checks must never stall teardown, recovery, or a server switch.
            val executor: java.util.concurrent.Executor = if (body == null) probes else worker
            try {
                executor.execute {
                    val measured = runCatching {
                        if (!checks.current(job) || !current()) return@runCatching 0
                        if (body != null) {
                            AndroidProxyCheck.candidate(context, body, checks, job, ::current)
                        } else {
                            fun sameUplink(): Boolean {
                                val link = service!!.connectivity.getLinkProperties(session!!.network)
                                val name = link?.interfaceName ?: return false
                                return NetworkInterface.getByName(name)?.index == session.linkIndex &&
                                    service.physicalNetwork() == session.network
                            }
                            if (!sameUplink() || !checks.watch(job) { VpnEngine.stopCheck(job.number) }) {
                                return@runCatching 0
                            }
                            val ms = VpnEngine.checkActive(job.number)
                            if (sameUplink()) ms else 0
                        }
                    }.getOrDefault(0)
                    // A suspended main looper must not restart the proof lifetime.
                    val measuredAt = SystemClock.elapsedRealtime()
                    main.post {
                        val now = SystemClock.elapsedRealtime()
                        if (!checks.finish(job) || !current()) {
                            reply(null, "unavailable")
                        } else if (measured in 1..8000 &&
                            (if (body != null) ProxyProof.fresh(measuredAt, now)
                             else captured.proof.record(measuredAt, measured, now))) {
                            reply(measured, "")
                        } else {
                            reply(null, if (measured == -1) "unsupported" else "unavailable")
                        }
                    }
                }
            } catch (_: java.util.concurrent.RejectedExecutionException) {
                checks.finish(job)
                reply(null, "unavailable")
            }
        }

        // Go matches JSON field names case-insensitively. Refuse ambiguous bodies
        // instead of measuring a different port from the one selected by Go.
        private fun sessionPort(body: String): Int? = JsonReader(StringReader(body)).use { reader ->
            reader.beginObject()
            var uri: String? = null
            while (reader.hasNext()) {
                val key = reader.nextName()
                if (key.equals("uri", ignoreCase = true)) {
                    if (uri != null || key != "uri") return null
                    uri = reader.nextString()
                } else reader.skipValue()
            }
            reader.endObject()
            uri?.let(::tcpPort)
        }

        fun endpointPing(reply: (Int?, String) -> Unit) {
            val service = owner
            val session = service?.active
            if (service == null || session == null || pending != null) return reply(null, "unavailable")
            if (Build.VERSION.SDK_INT < 29) return reply(null, "unsupported")
            fun current() = service.canConnect(session.generation) && session === service.active &&
                session.snapshot === visibleSession() && VpnEngine.route.protect {
                    it.service === service && it.network == session.network
                }
            if (!current()) return reply(null, "unavailable")
            try {
                probes.execute {
                    var error = "unavailable"
                    val ms = runCatching {
                        val port = runCatching { sessionPort(session.body) }.getOrNull()
                        val ip = InetAddresses.parseNumericAddress(session.ip)
                        if (port == null || !remoteAddress(ip) || service.isLockdownEnabled) {
                            error = "unsupported"
                            return@runCatching null
                        }
                        fun sameLink(): Boolean {
                            val name = service.connectivity.getLinkProperties(session.network)?.interfaceName
                            return name != null && NetworkInterface.getByName(name)?.index == session.linkIndex &&
                                service.physicalNetwork() == session.network
                        }
                        if (!sameLink()) return@runCatching null
                        measureTcp(ip, port, ::current, bind = { socket ->
                            VpnEngine.route.protect { target ->
                                if (target.service !== service || target.network != session.network ||
                                    !service.protect(socket)) return@protect false
                                target.network.bindSocket(socket)
                                !service.isLockdownEnabled
                            }
                        }, clock = SystemClock::elapsedRealtime)?.takeIf {
                            !service.isLockdownEnabled && sameLink()
                        }
                    }.getOrNull()
                    main.post {
                        if (current()) reply(ms, error) else reply(null, "unavailable")
                    }
                }
            } catch (_: java.util.concurrent.RejectedExecutionException) {
                reply(null, "unavailable")
            }
        }

        /** Read only on request, off the UI thread, and never across a profile switch. */
        fun diagnostics(method: String, reply: (Any?) -> Unit) {
            if (method == "protection" && Build.VERSION.SDK_INT < 29) {
                reply(mapOf("supported" to false))
                return
            }
            val service = owner
            val session = visibleSession()
            val id = generation.current
            if (service == null || session.state != "running" || pending != null) {
                reply(null)
                return
            }
            fun current() = service.current(id) && session === visibleSession()
            worker.execute {
                val value = if (current() && service.active?.snapshot === session) runCatching {
                    when {
                        method == "routes" && VpnEngine.loaded -> VpnEngine.routes()
                        method == "protection" && Build.VERSION.SDK_INT >= 29 -> mapOf(
                            "supported" to true,
                            "alwaysOn" to service.isAlwaysOn,
                            "lockdown" to service.isLockdownEnabled
                        )
                        else -> null
                    }
                }.getOrNull() else null
                main.post { reply(if (current()) value else null) }
            }
        }

        private fun record(message: String, failure: Boolean = false) = synchronized(events) {
            if (events.size >= 50) events.removeFirst()
            events.addLast(JSONObject().put("message", message)
                .put("level", if (failure) "error" else "info")
                .put("time", java.time.Instant.now().toString()))
        }

        fun validateAppScope(
            context: Context, args: Any?, reply: MethodChannel.Result, permissionPending: () -> Boolean
        ) {
            fun busy() = owner != null || pending != null || permissionPending()
            worker.execute {
                val active = busy()
                val valid = !active && try {
                    AppScope(context).resolve(SubscriptionScope.validation(args))
                    true
                } catch (_: Exception) {
                    false
                }
                main.post {
                    when {
                        active || busy() -> reply.error("active", null, null)
                        !valid -> reply.error("invalid", null, null)
                        else -> reply.success(null)
                    }
                }
            }
        }

        // Serialize policy commits with FD creation, teardown and Always-on restore.
        fun saveAppScope(context: Context, args: Any?, reply: MethodChannel.Result) {
            worker.execute {
                if (owner != null) {
                    main.post { reply.error("active", null, null) }
                    return@execute
                }
                try {
                    AppScope(context).save(args)
                    main.post { reply.success(null) }
                } catch (_: Exception) {
                    main.post { reply.error("invalid", null, null) }
                }
            }
        }

        fun forgetSource(context: Context, args: Any?, reply: MethodChannel.Result, release: () -> Unit) {
            val service = owner
            val id = generation.current
            val session = visibleSession()
            fun current() = generation.current == id && !generation.stopping && pending == null &&
                owner === service && visibleSession() === session
            fun finish(success: Boolean) {
                release()
                if (success && current()) reply.success("{\"forgotten\":true}")
                else reply.error("unavailable", null, null)
            }
            if (!current()) return finish(false)
            worker.execute {
                val success = try {
                    val target = forgetTarget(args)
                    LastSession(context).forgetSource(target) {
                        val active = service?.active
                        current() && (active == null || active.generation == id) &&
                            canForgetSource(target, session, service?.tunnel != null, active?.snapshot, service?.desired)
                    }
                    true
                } catch (_: Exception) {
                    false
                }
                main.post { finish(success) }
            }
        }

        fun forgetWireGuard(context: Context, args: Any?, reply: MethodChannel.Result) {
            val id = generation.current
            if (pending != null || args !is String || args.length !in 1..10000) {
                reply.error("unavailable", null, null)
                return
            }
            worker.execute {
                try {
                    val array = JSONObject(args).getJSONArray("fingerprints")
                    require(array.length() in 1..500)
                    val targets = (0 until array.length()).map { array.get(it) as String }.toSet()
                    LastSession(context).forgetWireGuard(targets, { JSONObject(it).get("uri") as String }) {
                        val session = snapshot
                        generation.current == id &&
                            canForgetWireGuard(session.state, session.identity?.fingerprint.orEmpty(), targets)
                    }
                    main.post { reply.success("{\"forgotten\":true}") }
                } catch (_: Exception) {
                    main.post { reply.error("unavailable", null, null) }
                }
            }
        }

        fun connect(context: Context, body: String, reply: MethodChannel.Result) {
            checks.cancel()
            if (pending != null) {
                reply.error("vpn_error", "Подключение уже выполняется.", null)
                return
            }
            try {
                // onStartCommand runs on the same looper after this call returns.
                val id = generation.advance { operation ->
                    context.startForegroundService(Intent(context, VelumVpnService::class.java)
                        .setAction(CONNECT).putExtra("operation", operation)) != null
                }
                pending = Command(id, body, reply)
            } catch (_: Exception) {
                reply.error("vpn_error", "Android не разрешил запуск службы VPN.", null)
            }
        }

        fun disconnect(context: Context, reply: MethodChannel.Result) {
            val service = owner
            if (service != null && Build.VERSION.SDK_INT >= 29) {
                val restricted = NotificationStop.readPolicy { service.isAlwaysOn || service.isLockdownEnabled }
                if (restricted != false) {
                    val message = if (restricted == true) "Сначала отключите постоянный VPN в настройках Android."
                        else "Не удалось проверить настройки постоянного VPN в Android."
                    reply.error("vpn_error", message, null)
                    return
                }
            }
            pending?.reply?.error("vpn_error", "Подключение отменено.", null)
            pending = null
            finishSession(context, reply, false)
        }

        private fun finishSession(context: Context, reply: MethodChannel.Result?, revoked: Boolean) {
            checks.cancel()
            // After process death or before onCreate, a saved request can
            // outlive the service. Explicit disconnect still has to erase it.
            val service = owner
            snapshot = Snapshot("disconnecting")
            generation.forget(worker, storage = { LastSession(context) }, release = {
                service?.desired = null
                service?.release()
            }) { id, cleared ->
                val failure = "VPN отключён. Не удалось подтвердить удаление настроек восстановления."
                if (!cleared) record(failure, true)
                main.post {
                    if (generation.finishStop(id)) {
                        snapshot = when {
                            !cleared -> Snapshot("error", failure)
                            revoked -> Snapshot("error", "Разрешение VPN отозвано.")
                            else -> Snapshot()
                        }
                        record(if (revoked) "Разрешение VPN отозвано" else "VPN отключён")
                        // A system start during cleanup may have created an
                        // idle foreground service. A newer connect owns its own ID.
                        owner?.stopForeground(STOP_FOREGROUND_REMOVE)
                        owner?.stopSelf()
                    }
                    if (cleared) reply?.success(status()) else reply?.error("vpn_error", failure, null)
                }
            }
        }
    }

    private val connectivity by lazy { getSystemService(ConnectivityManager::class.java) }

    @Suppress("DEPRECATION")
    private fun startTraffic(): SessionTraffic? {
        val uid = Process.myUid()
        var bound: Pair<Network, String>? = null
        return SessionTraffic.start(tun = {
            if (Build.VERSION.SDK_INT < 31) return@start null
            // Interface names are reused. Pin the Android network and verify
            // ownership, name and tunnel address again on every sample.
            val networks = bound?.let { arrayOf(it.first) } ?: connectivity.allNetworks
            val link = networks.mapNotNull { network ->
                val caps = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
                if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) || caps.ownerUid != uid) {
                    return@mapNotNull null
                }
                val props = connectivity.getLinkProperties(network) ?: return@mapNotNull null
                val matches = props.linkAddresses.any {
                    it.address.hostAddress == TUN_ADDRESS && it.prefixLength == TUN_PREFIX
                }
                if (!matches) return@mapNotNull null
                props.interfaceName?.takeIf { it.isNotBlank() }?.let { network to it }
            }.singleOrNull() ?: return@start null
            if (bound != null && link != bound) return@start null
            bound = link
            SessionTraffic.Counters(TrafficStats.getTxBytes(link.second), TrafficStats.getRxBytes(link.second))
        }, uid = {
            SessionTraffic.Counters(TrafficStats.getUidTxBytes(uid), TrafficStats.getUidRxBytes(uid))
        })
    }

    private val saved by lazy { LastSession(this) }
    private var latestStartId = 0 // main looper only
    @Volatile private var revokePending = false
    private data class Tunnel(val descriptor: ParcelFileDescriptor, val mtu: Int, val ipv6: Boolean, val apps: AppScope.Policy)
    // The main looper only checks presence. The worker alone owns and closes the FD.
    @Volatile private var tunnel: Tunnel? = null
    // On API 34 TUN removal can precede AMS processing the app's death.
    // A failed scheduleUnbindService on the dead binder then drops this service
    // from the process's running list before AMS can schedule a sticky restart.
    // Match Vpn.establish()'s intent so a local client remains during that window.
    // Only Android decides when to restart. The callbacks take no action.
    private val localConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, service: IBinder) = Unit
        override fun onServiceDisconnected(name: ComponentName) = Unit
    }
    private val localBinding = TunnelBinding(bind = { flags ->
        val intent = Intent(VpnService.SERVICE_INTERFACE).setClass(this, VelumVpnService::class.java)
        applicationContext.bindService(intent, localConnection, flags)
    }, unbind = { applicationContext.unbindService(localConnection) })
    @Volatile private var active: ActiveSession<Network, Snapshot>? = null // worker writes, manual probe reads
    private var observed: ScheduledFuture<*>? = null
    private var desired: SessionRequest? = null
    private val retry = RetrySchedule()
    private var registered = false
    private var wakeRegistered = false
    private val wakeReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_SCREEN_ON -> Unit
                PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED ->
                    if (context.getSystemService(PowerManager::class.java)?.isDeviceIdleMode != false) return
                else -> return
            }
            val id = generation.current
            worker.execute { schedule(id, null) }
        }
    }

    private val observer = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = changed(network, NetworkEvent.AVAILABLE)
        override fun onLost(network: Network) = changed(network, NetworkEvent.LOST)
        override fun onLinkPropertiesChanged(network: Network, props: LinkProperties) =
            changed(network, NetworkEvent.UPDATED)
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) =
            changed(network, NetworkEvent.capabilities(caps.usableUplink()))

        private fun changed(network: Network, event: NetworkEvent) {
            val observedId = generation.current
            // The new route may already be binding sockets in native start,
            // before active is published or while persistence is blocked.
            val proof = VpnEngine.route.target?.takeIf {
                it.service === this@VelumVpnService && it.network == network
            }?.proof
            event.enqueue(worker, proof) {
                val id = event.sessionId(observedId, active?.readerGeneration, generation)
                if (!canConnect(id)) return@enqueue
                val accepted = desired ?: return@enqueue
                // While a manual replacement is queued, a lost reader still
                // needs detaching. Only the new command may start its retry.
                val canRetry = retry.pending(id)
                // A recovered Network may already have a new reader under
                // the same generation by the time the worker sees the loss.
                val selected = active?.network == network && active?.snapshot?.proof === proof
                val delay = event.retrySeconds(selected, snapshot.state == "reconnecting") {
                    snapshot = Snapshot("reconnecting", identity = accepted.identity)
                    if (canRetry) notifyState("Повторное подключение", id)
                    stopEngine()
                } ?: return@enqueue
                if (canRetry) schedule(id, delay)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        checks.cancel()
        owner = this
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "VPN Velum", NotificationManager.IMPORTANCE_LOW)
        )
        val networks = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        connectivity.registerNetworkCallback(networks, observer)
        registered = true
    }

    private fun registerWakeReceiver() {
        if (wakeRegistered) return
        try {
            registerReceiver(wakeReceiver, IntentFilter(Intent.ACTION_SCREEN_ON).apply {
                addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
            })
            wakeRegistered = true
        } catch (_: SecurityException) {
            record("Android ограничил получение уведомлений о пробуждении.", true)
        }
    }

    private fun notificationStop(uri: String?) =
        NotificationStop.decide(visibleSession().state, pending != null, tunnel != null, generation, uri) {
            if (Build.VERSION.SDK_INT >= 29) isAlwaysOn || isLockdownEnabled else null
        }

    private fun notification(message: String, id: Long?): Notification {
        val uri = id?.let { generation.stopUri(it) }
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), flags)
        return Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_velum)
            .setContentTitle("Velum").setContentText(message).setOngoing(true)
            .setContentIntent(open).apply {
                if (uri != null && notificationStop(uri) == NotificationStop.END_SESSION) {
                    val stop = PendingIntent.getService(this@VelumVpnService, 1,
                        Intent(this@VelumVpnService, VelumVpnService::class.java)
                            .setAction(STOP).setData(Uri.parse(uri)), PendingIntent.FLAG_IMMUTABLE)
                    addAction(Notification.Action.Builder(null, "Отключить", stop).build())
                }
            }.build()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        latestStartId = startId
        if (intent?.action == STOP) {
            // Recheck on delivery. A rejected STOP must not change Android's
            // restart policy, and a cold stale STOP must not clear LastSession.
            when (notificationStop(intent.dataString)) {
                NotificationStop.KEEP_STICKY -> return START_STICKY
                NotificationStop.STOP_IDLE -> stopSelfResult(startId)
                NotificationStop.END_SESSION -> finishSession(this, null, false)
            }
            return START_NOT_STICKY
        }
        val command = if (intent?.action == CONNECT) {
            val next = pending?.takeIf { it.generation == intent.getLongExtra("operation", -1) }
            if (next != null) pending = null
            // Destruction can invalidate a dispatched command before delivery.
            if (next == null || !canConnect(next.generation)) {
                next?.reply?.error("vpn_error", "Подключение отменено.", null)
                if (!NotificationStop.idle(visibleSession().state, pending != null)) return START_STICKY
                stopSelfResult(startId)
                return START_NOT_STICKY
            }
            next
        } else null
        try {
            startForeground(ID, notification("Подготовка VPN", id = null))
        } catch (_: Exception) {
            val message = "Не удалось запустить службу VPN с уведомлением."
            record(message, true)
            // A cold system start has no Activity waiting for a reply.
            // Preserve any pending disconnect, revoke, or active session.
            if (command == null && pending == null && visibleSession().state == "disconnected") {
                snapshot = Snapshot("error", message)
            }
            command?.reply?.error("vpn_error", message, null)
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        // An Always-on start can coincide with an explicit request or an
        // existing session. Only the first restore should read the saved file.
        val state = visibleSession().state
        if (command == null && (pending != null || state !in setOf("disconnected", "error"))) {
            notifyState(if (state == "running") "Туннель активен" else "Подготовка VPN",
                active?.generation ?: generation.current)
            return START_STICKY
        }
        checks.cancel()
        val id = command?.generation ?: generation.advance()
        // A cancelled cold CONNECT or stale STOP needs no wake listener.
        registerWakeReceiver()
        if (state == "disconnected" || state == "error" || state == "disconnecting") {
            // Publish before disk or DNS work. Flutter auto-connect must see
            // that a system restore already owns the pending connection.
            snapshot = Snapshot("connecting")
        }
        worker.execute {
            if (!canConnect(id)) {
                main.post { command?.reply?.error("vpn_error", "Подключение отменено.", null) }
                return@execute
            }
            val body = command?.request ?: readRestoreRequest({ saved.read() }, { canConnect(id) }) { message ->
                record(message, true)
                snapshot = Snapshot("error", message)
                stopFailedRequest(id)
            } ?: return@execute
            applyRequest(body, id, command?.reply)
        }
        return START_STICKY
    }

    private fun current(id: Long) = owner === this && id == generation.current

    private fun canConnect(id: Long) = owner === this && generation.canConnect(id, revokePending)

    private fun stopFailedRequest(id: Long) {
        // An ignored STOP or duplicate Always-on start can advance Android's
        // startId without replacing the request that just failed.
        main.post { if (current(id)) stopSelfResult(latestStartId) }
    }

    private fun schedule(id: Long, seconds: Long?) {
        if (!canConnect(id)) return
        val delay = retry.reserve(id, SystemClock.elapsedRealtime(), seconds?.times(1000L),
            SystemClock.uptimeMillis()) ?: return
        observed?.cancel(false)
        observed = worker.schedule({
            retry.clearDeadline()
            if (canConnect(id)) {
                desired?.let { applyRequest(it.body, id, null) }
            }
        }, delay, TimeUnit.MILLISECONDS)
    }

    @Suppress("DEPRECATION")
    private fun physicalNetwork(): Network? = connectivity.allNetworks.mapNotNull { network ->
        val caps = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
        if (!caps.usableUplink()) return@mapNotNull null
        val score = (if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) 4 else 0) +
            (if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) 2
             else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) 1 else 0)
        network to score
    }.maxByOrNull { it.second }?.first

    private fun applyRequest(body: String, id: Long, reply: MethodChannel.Result?) {
        val previous = active
        var replaced = false
        var checkingApps = false
        // A corrupt saved request cannot recover by waiting for a network.
        // Leave the profile picker usable, including under Always-on.
        var retryable = false
        var accepted = false
        var message = "Проверьте адрес сервера и параметры профиля."
        try {
            if (!canConnect(id)) return
            if (tunnel == null) {
                // A sticky restore has no Activity to request consent. A
                // revoked grant cannot be repaired by network callbacks.
                message = "Android не разрешил подключение VPN. Откройте Velum и разрешите VPN."
                check(VpnService.prepare(this) == null)
                message = "Проверьте адрес сервера и параметры профиля."
            }
            val session = AndroidSession.parse(body)
            val bytes = session.engineBody.toByteArray()
            if (!VpnEngine.loaded || !VpnEngine.setup(noBackupFilesDir.absolutePath)) {
                message = "Не удалось загрузить сетевое ядро Velum."
                error("JNI unavailable")
            }
            val host = VpnEngine.endpoint(bytes)
            require(host.isNotBlank())
            val request = JSONObject(session.engineBody)
            val settings = request.getJSONObject("settings")
            val uri = request.getString("uri")
            val candidate = SessionRequest(body, uri, request.opt("profileSource"))
            if (reply == null && desired == null) desired = candidate
            message = "Проверьте список приложений VPN. Пакет мог измениться или быть удалён."
            checkingApps = true
            val scope = AppScope(this)
            val apps = scope.resolve(session.apps)
            message = "Для изменения списка приложений сначала отключите VPN."
            requireSameScope(tunnel?.apps, apps)
            checkingApps = false
            // A valid but split app policy is incompatible with the new
            // candidate. Preserve the running tunnel on a manual rejection.
            if (!WireGuardImport.permitsScope(uri, apps.mode, apps.identities.size)) {
                message = "Для WireGuard выберите все приложения в настройках VPN."
                error("incompatible app policy")
            }
            message = "Нет доступной сети. Проверьте Wi-Fi или мобильные данные."
            retryable = true
            val network = physicalNetwork() ?: error("offline")
            val link = connectivity.getLinkProperties(network) ?: error("link unavailable")
            val name = link.interfaceName ?: error("missing interface")
            val index = NetworkInterface.getByName(name)?.index ?: error("link lost")
            require(index > 0)
            message = "Не удалось определить IP сервера."
            val requestDns = resolver.submit<List<String>> {
                network.getAllByName(host).mapNotNull(InetAddress::getHostAddress)
            }
            val addresses = try {
                requestDns.get(5, TimeUnit.SECONDS)
            } finally {
                requestDns.cancel(true)
            }
            val ip = addresses.firstOrNull { it == previous?.ip } ?: addresses.first()
            if (!canConnect(id)) return
            // DNS may have blocked while an installed package was replaced.
            checkingApps = true
            scope.validate(apps)
            checkingApps = false
            if (reply == null && previous != null && previous.body == body &&
                previous.network == network && previous.linkIndex == index && previous.ip == ip && snapshot.state == "running") {
                retry.resetBackoff()
                schedule(id, 60)
                return
            }
            message = "Настройки сервера отклонены ядром."
            retryable = false
            check(VpnEngine.prepare(bytes, ip, name, index, link.mtu))
            retryable = true
            if (!canConnect(id)) return
            if (tunnel == null) snapshot = Snapshot("connecting")
            message = "Android не создал VPN-интерфейс. Проверьте разрешение и постоянный VPN."
            val mtu = settings.optInt("mtu", 1400)
            val ipv6 = settings.optBoolean("ipv6", true)
            val existing = tunnel
            checkingApps = true
            scope.validate(apps)
            checkingApps = false
            // libbox duplicates this FD. Replacing the OS tunnel on every
            // handoff leaves previous Android interfaces down but allocated.
            val linkFd = if (existing != null) {
                if (existing.mtu != mtu || existing.ipv6 != ipv6 || existing.apps != apps) {
                    message = "Для изменения MTU, IPv6 или приложений сначала отключите VPN."
                    error("tunnel layout changed")
                }
                existing.descriptor
            } else {
                val builder = Builder().setSession("Velum").setMtu(mtu)
                    .addAddress(TUN_ADDRESS, TUN_PREFIX).addRoute("0.0.0.0", 0)
                    .addDnsServer("172.28.0.2").setUnderlyingNetworks(arrayOf(network))
                if (ipv6) builder.addAddress("fdfe:7665:6c75::1", 126).addRoute("::", 0)
                // A package can change while DNS and engine preparation run.
                checkingApps = true
                apps.applyTo(builder)
                checkingApps = false
                if (!canConnect(id)) return
                val fd = builder.establish() ?: run {
                    // Permission may have changed during DNS or preparation.
                    retryable = VpnService.prepare(this) == null
                    if (!retryable) message = "Android отозвал разрешение VPN. Подключитесь заново."
                    error("no interface")
                }
                // From establish() onward recovery owns the original FD.
                // Keep it paused if a package changed during establishment.
                tunnel = Tunnel(fd, mtu, ipv6, apps)
                if (Build.VERSION.SDK_INT == 34 && !localBinding.attach()) {
                    record("Android отклонил локальную привязку службы VPN.", true)
                }
                fd
            }
            message = "Не удалось запустить VPN."
            val fd = linkFd.fd
            check(fd >= 0)
            val proof = ProxyProof()
            val route = VpnEngine.Route(this, network, proof) {
                owner === this && proof.permitsDial(generation, id, revokePending)
            }
            val started = VpnEngine.route.startOnNetwork(
                route, current = { canConnect(id) },
                verifyLink = {
                    message = "Сеть изменилась во время подключения."
                    check(!proof.lost && connectivity.getNetworkCapabilities(network)?.usableUplink() == true &&
                        connectivity.getLinkProperties(network)?.interfaceName == name &&
                        NetworkInterface.getByName(name)?.index == index)
                    message = "Не удалось запустить VPN."
                },
                verifyApps = {
                    checkingApps = true
                    scope.validate(apps)
                    checkingApps = false
                },
                closeActive = {
                    checks.cancel()
                    replaced = true
                    if (existing != null) {
                        snapshot = Snapshot("reconnecting", identity = desired?.identity)
                    }
                    VpnEngine.closeActive()
                },
                start = { VpnEngine.start(fd) },
                publish = {
                    // The initial Builder already supplied the Android uplink.
                    existing == null || previous?.network == network || setUnderlyingNetworks(arrayOf(network))
                }
            )
            if (!started) return
            val state = Snapshot("running", "", candidate.identity, SystemClock.elapsedRealtime(), startTraffic(), proof = proof)
            message = "Не удалось сохранить параметры восстановления."
            val forget = { revokePending || generation.forgotten(id) }
            if (!candidate.persist(saved, forget) { canConnect(id) }) return
            active = ActiveSession(id, body, network, ip, index, state)
            desired = candidate
            retry.resetBackoff()
            snapshot = state
            record("VPN-интерфейс запущен")
            notifyState("Туннель активен", id)
            schedule(id, 60)
            accepted = true
        } catch (_: Exception) {
            if (!canConnect(id)) return
            checkingApps = invalidTunnelScope(checkingApps, reply != null, replaced, tunnel?.apps, desired?.body) {
                AppScope(this).resolve(AndroidSession.parse(it).apps)
            }
            if (!canConnect(id)) return
            // HOLD_SCOPE stops the reader itself, retaining the original TUN.
            if (replaced && !checkingApps) stopEngine()
            if (checkingApps) {
                message = "Список приложений изменился. Отключите VPN и заново выберите приложения."
            }
            record(message, true)
            when (Recovery.decide(checkingApps, tunnel != null, active != null,
                    desired != null, reply == null, retryable,
                    reconnecting = snapshot.visible.state == "reconnecting")) {
                Recovery.HOLD_SCOPE -> {
                    // Android still owns the same package selection. No fallback to all apps.
                    desired = null
                    stopEngine()
                    snapshot = Snapshot("reconnecting", message, scopeInvalid = true)
                    notifyState("Туннель приостановлен. Проверьте список приложений.", id)
                }
                Recovery.RETRY_ACCEPTED -> {
                    // Keep the original FD as a sink while the last accepted request
                    // is retried. Never let a failed candidate become the next retry.
                    snapshot = Snapshot("reconnecting", message, desired?.identity)
                    notifyState("Повторное подключение", id)
                    schedule(id, retry.nextSeconds())
                }
                Recovery.KEEP_ACTIVE -> {
                    val retained = checkNotNull(active).retainedBy(id)
                    active = retained
                    snapshot = retained.snapshot
                    notifyState("Предыдущий туннель активен", id)
                    schedule(id, 60)
                }
                Recovery.STOP -> {
                    desired = null
                    release()
                    snapshot = Snapshot("error", message, scopeInvalid = checkingApps)
                    stopFailedRequest(id)
                }
            }
        } finally {
            if (VpnEngine.loaded) VpnEngine.close(false)
            if (replaced && (owner !== this || !Recovery.keepReader(id, generation, accepted, revokePending))) {
                stopEngine()
            }
            if (reply != null) {
                main.post(connectReply(accepted, message, current = { canConnect(id) },
                    snapshot = { visibleSession() }, status = { encodeStatus(it, connectReply = true) },
                    success = reply::success,
                    failure = { reply.error("vpn_error", it, null) }))
            }
        }
    }

    private fun notifyState(message: String, id: Long) {
        if (!canConnect(id)) return
        val posted = updateVpnNotification {
            getSystemService(NotificationManager::class.java).notify(ID, notification(message, id))
        }
        if (!posted) record("Не удалось обновить уведомление VPN.", true)
    }

    private fun stopEngine(retainTunnel: Boolean = true) {
        checks.cancel()
        retry.clearDeadline()
        observed?.cancel(false)
        observed = null
        // The serial worker still owns this TUN even if the next connect
        // is queued. A destroyed or revoked service must not update Android.
        val paused = retainTunnel && tunnel != null && owner === this && !revokePending && !generation.stopping
        val updated = VpnEngine.route.stop(paused) { setUnderlyingNetworks(emptyArray()) }
        if (VpnEngine.loaded) VpnEngine.close(true)
        active = null
        if (!updated) record("Android не подтвердил сброс сети приостановленного VPN.", true)
    }

    private fun release() {
        stopEngine(retainTunnel = false)
        val old = tunnel
        tunnel = null
        try {
            old?.descriptor?.close()
        } catch (_: java.io.IOException) {
            record("Android сообщил об ошибке закрытия VPN-интерфейса.", true)
        } finally {
            if (!localBinding.detach()) record("Не удалось снять локальную привязку службы VPN.", true)
        }
    }

    override fun onRevoke() {
        // Android can notify us off the main thread just before onDestroy.
        revokePending = true
        if (owner === this) checks.cancel()
        main.post { finishRevoke() }
    }

    private fun finishRevoke() {
        if (owner !== this || !revokePending) return
        pending?.reply?.error("permission_denied", "Разрешение VPN отозвано.", null)
        pending = null
        finishSession(this, null, true)
        revokePending = false
    }

    override fun onDestroy() {
        if (wakeRegistered) unregisterReceiver(wakeReceiver)
        if (registered) connectivity.unregisterNetworkCallback(observer)
        if (owner === this) {
            checks.cancel()
            finishRevoke()
            owner = null
            if (!generation.destroyOwner()) {
                // finishSession has already queued release on the same worker.
                super.onDestroy()
                return
            }
            if (snapshot.state != "error") snapshot = Snapshot()
        }
        worker.execute {
            try {
                // If destruction beat the posted callback, invalidate this
                // session before the next instance can restore on this worker.
                if (revokePending) saved.clearVerified()
            } catch (_: Exception) {
                record("Не удалось подтвердить удаление настроек восстановления.", true)
            } finally {
                release()
            }
        }
        super.onDestroy()
    }
}
