package app.velum

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Process
import android.os.UserHandle
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest

/** Device-local Android UID policy. Never included in a server profile or export. */
internal class AppScope(private val context: Context) {
    private companion object { val disk = Any() }
    private val file = AtomicFile(File(context.noBackupFilesDir, "vpn-apps-v1.json"))
    private val pm = context.packageManager

    data class Policy(val mode: String, val identities: Map<String, String>) {
        init {
            require(mode in setOf("all", "only", "except"))
            require((mode == "all") == identities.isEmpty() && identities.size <= 128)
        }

        fun applyTo(builder: VpnService.Builder) {
            for (name in identities.keys) {
                if (mode == "only") builder.addAllowedApplication(name)
                else builder.addDisallowedApplication(name)
            }
        }
    }

    private data class Identity(val app: ApplicationInfo, val id: String)

    // GET_SIGNATURES also works on API 26 and exposes the original signer
    // for a valid key rotation. Reject packages sharing an Android UID.
    @Suppress("DEPRECATION")
    private fun identity(launcher: ApplicationInfo): Identity {
        val name = launcher.packageName
        val info = pm.getPackageInfo(name, PackageManager.GET_SIGNATURES)
        val app = checkNotNull(info.applicationInfo)
        check(app.enabled && app.packageName == name && app.uid == launcher.uid)
        check(info.sharedUserId == null && pm.getPackagesForUid(app.uid)?.singleOrNull() == name)
        val certs = checkNotNull(info.signatures).map {
            android.util.Base64.encodeToString(
                MessageDigest.getInstance("SHA-256").digest(it.toByteArray()), android.util.Base64.NO_WRAP
            )
        }.sorted()
        require(certs.isNotEmpty())
        return Identity(app, app.uid.toString() + ":" + certs.joinToString(","))
    }

    fun read(): Policy = synchronized(disk) { readLocked() }

    private fun readLocked(): Policy {
        if (!file.baseFile.exists() && !File(file.baseFile.path + ".bak").exists()) {
            return Policy("all", emptyMap())
        }
        val value = JSONObject(file.readFully().decodeToString())
        val ids = value.getJSONObject("identities")
        val policy = Policy(value.getString("mode"), ids.keys().asSequence().associateWith { ids.getString(it) })
        validate(policy)
        return policy
    }

    fun validate(policy: Policy) {
        if (policy.mode == "all") return
        val allowed = launchers()
        for ((name, id) in policy.identities) {
            val launcher = requireNotNull(allowed[name])
            require(identity(launcher).id == id)
        }
    }

    private fun launchers() = pm.queryIntentActivities(
        Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0
    ).map { it.activityInfo.applicationInfo }
        .filter {
            it.packageName != context.packageName && it.uid != Process.myUid() &&
                Process.isApplicationUid(it.uid) &&
                UserHandle.getUserHandleForUid(it.uid) == Process.myUserHandle()
        }
        .associateBy { it.packageName }

    fun inventory(): Map<String, Any> {
        val saved = runCatching { read() }.getOrNull()
        val apps = launchers().mapNotNull { (name, launcher) ->
            runCatching {
                // A reinstall can race the launcher query. Use the same
                // PackageInfo for the displayed label and the selected signer.
                val (app, id) = identity(launcher)
                val label = pm.getApplicationLabel(app).toString().take(100)
                    .replace(Regex("[\\p{Cc}\\p{Cf}]"), "")
                mapOf("name" to name, "label" to label, "id" to id)
            }.getOrNull()
        }
        val visible = apps.associate { it.getValue("name") to it.getValue("id") }
        val valid = saved?.takeIf { p -> p.identities.all { (name, id) -> visible[name] == id } }
        return mapOf("mode" to (valid?.mode ?: "invalid"),
            "selected" to valid?.identities?.keys.orEmpty().toList(), "apps" to apps)
    }

    fun save(args: Any?) = synchronized(disk) {
        val data = args as Map<*, *>
        val selected = data["identities"] as Map<*, *>
        require(selected.size <= 128)
        val policy = Policy(data["mode"] as String, selected.entries.associate { it.key as String to it.value as String })
        validate(policy)
        val bytes = JSONObject().put("mode", policy.mode)
            .put("identities", JSONObject(policy.identities)).toString().toByteArray()
        val stream = file.startWrite()
        try {
            stream.write(bytes)
            file.finishWrite(stream)
        } catch (e: Exception) {
            file.failWrite(stream)
            throw e
        }
        check(readLocked() == policy)
    }
}
