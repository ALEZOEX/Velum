package app.velum

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** No remote URL, APK path, profile or VPN command is accepted by this channel. */
internal class UpdateChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val idle: () -> Boolean,
) {
    private val channel = MethodChannel(messenger, "app.velum/update")
    private val main = Handler(Looper.getMainLooper())
    private val worker = ThreadPoolExecutor(0, 1, 15, TimeUnit.SECONDS, ArrayBlockingQueue(6))
    private val prefs by lazy { activity.getSharedPreferences("app-updates", Context.MODE_PRIVATE) }
    private val official by lazy { UpdateArchive.supported(activity) }
    private val pending = mutableSetOf<MethodChannel.Result>()
    @Volatile private var closed = false
    @Volatile var foreground = false

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun unmetered(): Boolean {
        val manager = activity.getSystemService(ConnectivityManager::class.java)
        val caps = manager.getNetworkCapabilities(manager.activeNetwork) ?: return false
        return !manager.isActiveNetworkMetered &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
    }

    private fun info(): Map<String, Any> {
        if (!official) return mapOf("supported" to false)
        val dir = File(activity.cacheDir.canonicalFile, "velum-updates")
        check(dir.canonicalFile == dir && (dir.isDirectory || dir.mkdir()))
        @Suppress("DEPRECATION")
        val own = activity.packageManager.getPackageInfo(activity.packageName, 0)
        return mapOf(
            "supported" to true,
            "version" to checkNotNull(own.versionName),
            "abi" to UpdateArchive.abi(),
            "directory" to dir.path,
            "canInstall" to activity.packageManager.canRequestPackageInstalls(),
            "mode" to (prefs.getString("mode", "manual") ?: "manual"),
            "checkedAt" to prefs.getLong("checkedAt", 0L),
            "available" to prefs.getString("available", "").orEmpty(),
            "suppressed" to prefs.getString("suppressed", "").orEmpty(),
        )
    }

    fun readyForInstall(): Boolean = !closed && foreground && idle()

    private fun run(call: MethodCall): Any {
        check(!closed && (call.method == "info" || official))
        return when (call.method) {
            "info" -> info()
            "unmetered" -> foreground && unmetered()
            "mode" -> {
                val name = call.arguments as String
                require(name in setOf("manual", "notify", "unmetered"))
                check(prefs.edit().putString("mode", name).commit())
                true
            }
            "checked" -> {
                // Store only public release metadata, never a download URL.
                val offer = call.arguments as String
                require(offer.length <= 512)
                check(prefs.edit().putLong("checkedAt", System.currentTimeMillis())
                    .putString("available", offer).commit())
                true
            }
            "suppress" -> {
                val version = call.arguments as String
                require(version.length in 1..64)
                check(prefs.edit().putString("suppressed", version).commit())
                true
            }
            "verify", "install" -> {
                val data = call.arguments as Map<*, *>
                require(data.size == 4)
                val version = data["version"] as String
                val abi = data["abi"] as String
                val size = (data["size"] as Int).toLong()
                val digest = data["sha256"] as String
                val apk = UpdateArchive.verify(activity, version, abi, size, digest)
                if (call.method == "install") {
                    check(readyForInstall() && activity.packageManager.canRequestPackageInstalls())
                    UpdateInstaller.install(activity, apk, size, digest, this)
                }
                true
            }
            else -> error("unknown")
        }
    }

    private fun handle(call: MethodCall, reply: MethodChannel.Result) {
        if (call.method == "permission") {
            val opened = runCatching {
                check(!closed && foreground && call.arguments == null)
                val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.fromParts("package", activity.packageName, null))
                activity.startActivity(intent)
            }.isSuccess
            reply.success(opened)
            return
        }
        pending.add(reply)
        try {
            worker.execute {
                val result = runCatching { run(call) }
                main.post {
                    if (pending.remove(reply)) {
                        result.fold({ reply.success(it) }, { reply.error("update_failed", null, null) })
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            pending.remove(reply)
            reply.error("update_busy", null, null)
        }
    }

    fun close() {
        closed = true
        foreground = false
        channel.setMethodCallHandler(null)
        worker.shutdownNow()
        pending.forEach { it.error("update_cancelled", null, null) }
        pending.clear()
    }
}
