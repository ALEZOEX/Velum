package app.velum

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageInstaller.SessionParams
import android.content.pm.PackageManager
import android.os.Build
import android.widget.Toast
import java.io.File
import java.lang.ref.WeakReference
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

internal object UpdateInstaller {
    private class Request(val id: Int, activity: Activity, channel: UpdateChannel) {
        val owner = WeakReference(activity)
        private val source = WeakReference(channel)
        val action = "app.velum.UPDATE_RESULT.${UUID.randomUUID()}"
        var prompted = false // Receiver thread only.

        fun ready(activity: Activity): Boolean =
            !activity.isFinishing && !activity.isDestroyed && activity.hasWindowFocus() &&
                source.get()?.readyForInstall() == true
    }

    private val preparing = AtomicBoolean()
    private val current = AtomicReference<Request?>()
    private var lastReported: String? = null // Receiver thread only.

    // Only manual VPN requests participate. Android may still restore Always-on.
    fun blocksConnect(): Boolean = current.get() != null

    fun install(activity: Activity, apk: File, size: Long, sha256: String, channel: UpdateChannel) {
        check(preparing.compareAndSet(false, true))
        try {
            check(!blocksConnect())
            prepare(activity, apk, size, sha256, channel)
        } finally {
            preparing.set(false)
        }
    }

    private fun prepare(activity: Activity, apk: File, size: Long, sha256: String, channel: UpdateChannel) {
        val context = activity
        val directory = File(context.cacheDir, "velum-updates")
        val expected = File(directory, "candidate.apk")
        require(apk == expected && Files.isDirectory(directory.toPath(), NOFOLLOW_LINKS))
        require(Files.isRegularFile(apk.toPath(), NOFOLLOW_LINKS))
        require(size > 0 && apk.length() == size && sha256.matches(Regex("[a-fA-F0-9]{64}")))
        val digest = sha256.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        check(context.packageManager.canRequestPackageInstalls())
        val installer = context.packageManager.packageInstaller
        val state = context.getSharedPreferences("velum-update-install", Context.MODE_PRIVATE)

        // Recover only our recorded self-update, and only on a fresh user request.
        val previous = state.getInt("session", -1)
        if (previous != -1 && owns(context, previous)) {
            check(current.get()?.id != previous) { "Установка обновления уже запущена." }
            installer.abandonSession(previous)
            activity.runOnUiThread { notify(context, "Предыдущая установка была прервана.") }
        }

        val params = SessionParams(SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(size)
            if (Build.VERSION.SDK_INT >= 31) setRequireUserAction(SessionParams.USER_ACTION_REQUIRED)
        }
        val id = installer.createSession(params)
        var committed = false
        val request = Request(id, activity, channel)
        try {
            check(state.edit().putInt("session", id).putString("action", request.action).commit())
            installer.openSession(id).use { session ->
                session.openWrite("base.apk", 0L, size).use { output ->
                    val hash = MessageDigest.getInstance("SHA-256")
                    var remaining = size
                    Files.newInputStream(apk.toPath(), NOFOLLOW_LINKS).use { input ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            check(!Thread.currentThread().isInterrupted)
                            val count = input.read(buffer)
                            if (count < 0) break
                            require(count <= remaining)
                            output.write(buffer, 0, count)
                            hash.update(buffer, 0, count)
                            remaining -= count
                        }
                    }
                    require(remaining == 0L && MessageDigest.isEqual(hash.digest(), digest))
                    session.fsync(output)
                }
                val result = Intent(context, UpdateInstallReceiver::class.java).setAction(request.action)
                // PackageInstaller supplies status extras. Immutable callbacks fail on target 35+.
                val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
                val callback = PendingIntent.getBroadcast(context, id, result, flags)
                // Reserve after copying. Let any manual connect already running on
                // the main looper publish its VPN or permission state before commit.
                check(current.compareAndSet(null, request))
                val ready = FutureTask { request.ready(activity) }
                activity.runOnUiThread(ready)
                check(ready.get(15, TimeUnit.SECONDS))
                session.commit(callback.intentSender)
                committed = true
            }
        } finally {
            if (!committed) {
                current.compareAndSet(request, null)
                installer.abandonSession(id)
            }
        }
    }

    private fun owns(context: Context, id: Int): Boolean =
        context.packageManager.packageInstaller.mySessions.any {
            it.sessionId == id && it.installerPackageName == context.packageName &&
                it.appPackageName == context.packageName
        }

    fun receive(context: Context, result: Intent) {
        if (result.action == lastReported) return
        val id = result.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
        val status = result.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        val request = current.get()
        if (request == null) {
            // A cold receiver has no foreground owner. Do not launch UI after process death.
            val state = context.getSharedPreferences("velum-update-install", Context.MODE_PRIVATE)
            if (id < 0 || state.getInt("session", -1) != id ||
                result.action == null || state.getString("action", null) != result.action) return
            if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) cancel(context, id)
            report(context, result.action, status)
            return
        }
        if (result.action != request.action || id != request.id) return
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            if (request.prompted) return
            request.prompted = true
            try {
                val activity = checkNotNull(request.owner.get())
                check(owns(context, request.id))
                val prompt = confirmation(activity, result, request.id)
                check(request.ready(activity))
                activity.startActivity(prompt)
                return
            } catch (_: Exception) {
                cancel(context, id)
            }
        }
        if (current.compareAndSet(request, null)) report(context, result.action, status)
    }

    private fun cancel(context: Context, id: Int) {
        // Leave the recorded ID for recovery if the system is unavailable.
        runCatching {
            if (owns(context, id)) context.packageManager.packageInstaller.abandonSession(id)
        }
    }

    private fun report(context: Context, action: String?, status: Int) {
        lastReported = action
        when (status) {
            PackageInstaller.STATUS_SUCCESS -> Unit
            PackageInstaller.STATUS_FAILURE_ABORTED -> notify(context, "Установка обновления отменена.")
            else -> notify(context, "Не удалось установить обновление. Повторите попытку.")
        }
    }

    @Suppress("DEPRECATION")
    private fun confirmation(context: Context, result: Intent, id: Int): Intent {
        val incoming = checkNotNull(result.getParcelableExtra<Intent>(Intent.EXTRA_INTENT))
        val action = if (Build.VERSION.SDK_INT >= 29) "android.content.pm.action.CONFIRM_INSTALL"
            else "android.content.pm.action.CONFIRM_PERMISSIONS"
        require(incoming.action == action && incoming.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1) == id)
        val target = checkNotNull(incoming.`package`)
        require(incoming.component == null && incoming.selector == null && incoming.data == null)
        // Rebuild the system request. Never forward nested intents, flags or URI grants.
        val clean = Intent(action).setPackage(target).putExtra(PackageInstaller.EXTRA_SESSION_ID, id)
        val flags = PackageManager.MATCH_DEFAULT_ONLY or PackageManager.MATCH_SYSTEM_ONLY
        val handler = checkNotNull(context.packageManager.resolveActivity(clean, flags)?.activityInfo)
        check(handler.packageName == target && handler.exported)
        return clean.setClassName(target, handler.name)
    }

    private fun notify(context: Context, text: String) {
        Toast.makeText(context.applicationContext, text, Toast.LENGTH_LONG).show()
    }
}

class UpdateInstallReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = UpdateInstaller.receive(context, intent)
}
