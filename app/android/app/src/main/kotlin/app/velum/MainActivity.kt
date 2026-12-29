package app.velum

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.os.Build
import android.os.PersistableBundle
import android.content.Intent
import android.net.VpnService
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private companion object {
        val sourceGate = SourceGate()
    }

    @Volatile private var pending: Pair<String, MethodChannel.Result>? = null
    private var updates: UpdateChannel? = null
    private var scan: MethodChannel.Result? = null
    private var picker: LocalDocumentPicker? = null
    private var geoRequests: NativeRequests? = null
    private var geoImports: NativeRequests? = null
    private var configRequests: NativeRequests? = null
    private var apps: MethodChannel? = null
    private var privateScreen: MethodChannel? = null
    private var protectedContent = false
    private var ownsSecureFlag = false
    private var resumed = false
    private var screenRevision = 0
    private var clipboard: MethodChannel? = null
    private var channel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val documents = LocalDocumentPicker(applicationContext.contentResolver)
        picker = documents
        val geo = NativeRequests.geodata(noBackupFilesDir.absolutePath)
        geoRequests = geo
        val geoImport = NativeRequests.geodataImport(noBackupFilesDir.absolutePath)
        geoImports = geoImport
        val wireGuard = NativeRequests.wireGuard()
        configRequests = wireGuard
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val context = applicationContext
        privateScreen = MethodChannel(messenger, "velum/private_screen").apply {
            setMethodCallHandler { call, result ->
                val enabled = call.arguments as? Boolean
                if (call.method != "protect" || enabled == null) {
                    result.notImplemented()
                } else {
                    screenRevision++
                    protectedContent = enabled
                    val flag = WindowManager.LayoutParams.FLAG_SECURE
                    if (enabled && (window.attributes.flags and flag) == 0) {
                        window.addFlags(flag)
                        ownsSecureFlag = true
                    }
                    if (!enabled) releaseScreen()
                    result.success(true)
                }
            }
        }
        clipboard = MethodChannel(messenger, "velum/private_clipboard").apply {
            setMethodCallHandler { call, result ->
                val url = call.arguments as? String
                when {
                    call.method != "copy" -> result.notImplemented()
                    url == null || !hasWindowFocus() || url.length > 8192 ||
                        !url.startsWith("https://", ignoreCase = true) ||
                        url.any { it.isISOControl() } -> result.success(false)
                    else -> try {
                        val clip = ClipData.newPlainText("Velum", url)
                        clip.description.extras = PersistableBundle().apply {
                            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                        }
                        context.getSystemService(ClipboardManager::class.java)
                            .setPrimaryClip(clip)
                        result.success(true)
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                }
            }
        }
        updates = UpdateChannel(this, messenger) {
            pending == null && VelumVpnService.readyForUpdate()
        }
        apps = MethodChannel(messenger, "app.velum/apps",
            io.flutter.plugin.common.StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue()).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "mode" -> try {
                        result.success(AppScope(context).read().mode)
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                    "list" -> try {
                        result.success(AppScope(context).inventory())
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                    "validate" -> if (pending != null) result.error("active", null, null)
                        else VelumVpnService.validateAppScope(context, call.arguments, result) { pending != null }
                    "save" -> VelumVpnService.saveAppScope(context, call.arguments, result)
                    else -> result.notImplemented()
                }
            }
        }
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.velum/vpn").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "directory" -> result.success(noBackupFilesDir.absolutePath)
                    "scanQr" -> if (call.arguments == null && scan == null) {
                        scan = result
                        try {
                            startActivityForResult(Intent(context, QrCameraActivity::class.java), QrCameraActivity.REQUEST)
                        } catch (_: Exception) {
                            scan = null
                            result.error("camera_unavailable", null, null)
                        }
                    } else result.error("qr_busy", null, null)
                    "pickQr", "pickWireGuard", "pickGeo", "pickProfiles" -> {
                        val kind = when (call.method) {
                            "pickQr" -> LocalDocumentPicker.Kind.QR
                            "pickGeo" -> LocalDocumentPicker.Kind.GEO
                            "pickProfiles" -> LocalDocumentPicker.Kind.PROFILES
                            else -> LocalDocumentPicker.Kind.WIREGUARD
                        }
                        if (call.arguments == null && scan == null) {
                            documents.open(this@MainActivity, kind, result)
                        } else result.error(kind.code, null, null)
                    }
                    "wireguard" -> wireGuard.request(call.arguments, result)
                    "forgetSource" -> if (sourceGate.acquire()) {
                        VelumVpnService.forgetSource(context, call.arguments, result, sourceGate::release)
                    } else result.error("unavailable", null, null)
                    "forgetWireGuard" -> if (pending == null) {
                        VelumVpnService.forgetWireGuard(context, call.arguments, result)
                    } else result.error("unavailable", null, null)
                    "geodata" -> geo.request(call.arguments, result)
                    "geodata/import" -> geoImport.request(call.arguments, result)
                    "status" -> result.success(VelumVpnService.status())
                    "logs" -> result.success(VelumVpnService.logs())
                    "proxyCheck" -> {
                        val source = this
                        val request = ProxyCheckRequest.parse(call.arguments)
                        if (request == null || pending != null || updates?.foreground != true ||
                            UpdateInstaller.blocksConnect()) {
                            result.error("unavailable", null, null)
                        } else {
                            VelumVpnService.proxyCheck(context, source, request) { ms, error ->
                                if (channel === source) {
                                    if (ms != null) result.success("{\"latencyMs\":$ms}")
                                    else result.error(error, null, null)
                                }
                            }
                        }
                    }
                    "cancelProxyCheck" -> {
                        val id = ProxyCheckRequest.cancellation(call.arguments)
                        if (id == null) result.error("unavailable", null, null)
                        else {
                            VelumVpnService.cancelCheck(this, id)
                            result.success("{\"cancelled\":true}")
                        }
                    }
                    "endpointPing" -> if (call.arguments == null && pending == null) {
                        val source = this
                        VelumVpnService.endpointPing { latency, error ->
                            if (channel === source) {
                                if (latency != null) result.success("{\"latencyMs\":$latency}")
                                else result.error(error, null, null)
                            }
                        }
                    } else result.error("unavailable", null, null)
                    "routes", "protection" -> {
                        val source = this
                        VelumVpnService.diagnostics(call.method) { value ->
                            if (channel === source) {
                                if (value != null) result.success(value)
                                else result.error("unavailable", null, null)
                            }
                        }
                    }
                    "openVpnSettings" -> try {
                        startActivity(Intent(Settings.ACTION_VPN_SETTINGS))
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("unavailable", null, null)
                    }
                    "disconnect" -> {
                        cancelPermission()
                        VelumVpnService.disconnect(context, result)
                    }
                    "connect" -> {
                        VelumVpnService.cancelCheck(this)
                        val body = call.arguments as? String
                        if (body.isNullOrBlank() || body.length > MAX_SESSION_CHARS || pending != null) {
                            result.error("vpn_error", "Проверьте профиль или дождитесь ответа Android.", null)
                        } else if (UpdateInstaller.blocksConnect()) {
                            result.error("vpn_error", "Дождитесь завершения установки обновления.", null)
                        } else if (!sourceGate.acquire()) {
                            result.error("vpn_error", "Дождитесь завершения операции VPN.", null)
                        } else try {
                            val consent = VpnService.prepare(this@MainActivity)
                            if (consent == null) startVpn(body, result)
                            else {
                                pending = body to result
                                startActivityForResult(consent, 101)
                            }
                        } catch (_: Exception) {
                            pending = null
                            result.error("permission_denied", null, null)
                        } finally {
                            if (pending == null) sourceGate.release()
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun startVpn(body: String, reply: MethodChannel.Result) {
        VelumVpnService.connect(this, body, reply)
        // Android may still run a foreground service if notifications are denied.
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !getPreferences(MODE_PRIVATE).getBoolean("askedForNotifications", false)) {
            getPreferences(MODE_PRIVATE).edit().putBoolean("askedForNotifications", true).apply()
            runCatching { requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 102) }
        }
    }

    private fun takePermissionRequest() = pending?.also {
        pending = null
        sourceGate.release()
    }

    private fun cancelPermission() {
        takePermissionRequest()?.second?.error("permission_denied", null, null)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == QrCameraActivity.REQUEST) {
            val reply = scan
            scan = null
            when (resultCode) {
                Activity.RESULT_OK -> reply?.success(data?.getStringExtra("code"))
                Activity.RESULT_CANCELED -> reply?.success(null)
                else -> reply?.error("camera_unavailable", null, null)
            }
            return
        }
        if (LocalDocumentPicker.Kind.entries.any { it.request == requestCode }) {
            picker?.selected(requestCode, resultCode, data)
            return
        }
        if (requestCode != 101) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val (body, reply) = takePermissionRequest() ?: return
        if (UpdateInstaller.blocksConnect()) {
            reply.error("vpn_error", "Дождитесь завершения установки обновления.", null)
        } else if (resultCode == Activity.RESULT_OK && runCatching { VpnService.prepare(this@MainActivity) == null }.getOrDefault(false)) {
            startVpn(body, reply)
        } else reply.error("permission_denied", null, null)
    }

    // Keep the last sensitive surface protected while Android takes the task
    // snapshot. Give Flutter a frame to replace it before clearing the flag.
    private fun releaseScreen() {
        if (!resumed || protectedContent || !ownsSecureFlag) return
        val revision = ++screenRevision
        window.decorView.postOnAnimation {
            window.decorView.postOnAnimation {
                if (revision == screenRevision && resumed && !protectedContent && ownsSecureFlag) {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    ownsSecureFlag = false
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        releaseScreen()
        updates?.foreground = true
    }

    override fun onPause() {
        resumed = false
        channel?.let { VelumVpnService.cancelCheck(it) }
        updates?.foreground = false
        super.onPause()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channel?.let { VelumVpnService.cancelCheck(it) }
        updates?.close()
        updates = null
        cancelPermission()
        scan?.success(null)
        scan = null
        picker?.close()
        picker = null
        configRequests?.close()
        configRequests = null
        geoRequests?.close()
        geoRequests = null
        geoImports?.close()
        geoImports = null
        apps?.setMethodCallHandler(null)
        apps = null
        privateScreen?.setMethodCallHandler(null)
        privateScreen = null
        screenRevision++
        clipboard?.setMethodCallHandler(null)
        clipboard = null
        channel?.setMethodCallHandler(null)
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
