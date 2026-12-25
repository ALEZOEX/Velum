"""Run AppScope against synthetic PackageManager snapshots on the JVM, without Android."""
import os
from pathlib import Path
import subprocess
import tempfile


SOURCE = Path(__file__).resolve().parents[2] / 'app/android/app/src/main/kotlin/app/velum/AppScope.kt'
STUBS = {
    'Context': '''
package android.content
class Context(val noBackupFilesDir: java.io.File) {
    val packageName = "app.velum"
    val packageManager = android.content.pm.PackageManager()
}
class Intent(action: String) {
    companion object { const val ACTION_MAIN = "main"; const val CATEGORY_LAUNCHER = "launcher" }
    fun addCategory(category: String) = this
}
''',
    'Packages': '''
package android.content.pm
data class ApplicationInfo(val uid: Int, val label: String, val packageName: String = "test.app",
                           val enabled: Boolean = true)
data class PackageInfo(val applicationInfo: ApplicationInfo, val signatures: List<String>,
                       val sharedUserId: String? = null)
class ActivityInfo(val applicationInfo: ApplicationInfo)
class ResolveInfo(val activityInfo: ActivityInfo)
class PackageManager {
    companion object { const val GET_SIGNATURES = 64 }
    var launcher = ApplicationInfo(10123, "Original")
    var installed = PackageInfo(launcher, listOf("A", "B"))
    var owners: Array<String>? = arrayOf(launcher.packageName)
    fun queryIntentActivities(intent: android.content.Intent, flags: Int) =
        listOf(ResolveInfo(ActivityInfo(launcher)))
    fun getPackageInfo(name: String, flags: Int) = installed
    fun getApplicationLabel(app: ApplicationInfo) = app.label
    fun getPackagesForUid(uid: Int) = owners
}
''',
    'Process': '''
package android.os
object UserHandle { fun getUserHandleForUid(uid: Int) = uid / 100000 }
object Process {
    const val FIRST_APPLICATION_UID = 10000
    fun myUid() = 10124
    fun myUserHandle() = 0
    fun isApplicationUid(uid: Int) = uid % 100000 in FIRST_APPLICATION_UID..19999
}
''',
    'Util': '''
package android.util
object Base64 {
    const val NO_WRAP = 2
    fun encodeToString(data: ByteArray, flags: Int) = java.util.Base64.getEncoder().encodeToString(data)
}
class AtomicFile(val baseFile: java.io.File) {
    fun readFully(): ByteArray = error("No saved policy")
    fun startWrite(): java.io.OutputStream = error("Unexpected policy write")
    fun finishWrite(stream: java.io.OutputStream) {}
    fun failWrite(stream: java.io.OutputStream) {}
}
''',
    'Json': '''
package org.json
class JSONObject(value: Any? = null) {
    fun getJSONObject(key: String) = this
    fun keys() = emptyList<String>().iterator()
    fun getString(key: String): String = error("No saved policy")
    fun put(key: String, value: Any) = this
}
''',
    'Vpn': '''
package android.net
class VpnService {
    class Builder {
        val allowed = mutableListOf<String>()
        val excluded = mutableListOf<String>()
        fun addAllowedApplication(name: String) = allowed.add(name)
        fun addDisallowedApplication(name: String) = excluded.add(name)
    }
}
''',
    'ScopeTest': '''
package app.velum
import android.content.Context
import android.net.VpnService

fun main(args: Array<String>) {
    val context = Context(java.io.File(args.single()))
    val scope = AppScope(context)
    val pm = context.packageManager
    fun rows() = scope.inventory()["apps"] as List<*>
    fun app() = rows().single() as Map<*, *>
    val original = pm.installed
    val name = pm.launcher.packageName
    val ids = mapOf(name to (app()["id"] as String))
    val policy = AppScope.Policy("except", ids)
    scope.validate(policy)
    val except = VpnService.Builder().also(policy::applyTo)
    check(except.excluded == listOf(name) && except.allowed.isEmpty())
    val only = VpnService.Builder().also(policy.copy(mode = "only")::applyTo)
    check(only.allowed == listOf(name) && only.excluded.isEmpty())
    val all = VpnService.Builder().also(AppScope.Policy("all", emptyMap())::applyTo)
    check(all.allowed.isEmpty() && all.excluded.isEmpty())

    // The launcher query preceded a replacement. Never pair its old label with a new signer.
    val replacement = pm.launcher.copy(label = "Replacement")
    pm.installed = original.copy(applicationInfo = replacement, signatures = listOf("C"))
    check(app()["label"] == "Replacement") { "Stale launcher label paired with the new signer" }
    check(app()["id"] != ids[name])
    check(runCatching { scope.validate(policy) }.isFailure)
    check(runCatching { scope.save(mapOf("mode" to "except", "identities" to ids)) }
        .exceptionOrNull() is IllegalArgumentException)

    pm.installed = original.copy(applicationInfo = replacement.copy(uid = 10125))
    check(rows().isEmpty()) { "Launcher and installed UIDs disagree" }
    pm.launcher = pm.installed.applicationInfo
    check(app()["id"] != ids[name])
    check(runCatching { scope.validate(policy) }.isFailure)
    val reinstalled = policy.copy(identities = mapOf(name to (app()["id"] as String)))
    scope.validate(reinstalled)

    pm.launcher = original.applicationInfo
    check(runCatching { scope.validate(reinstalled) }.isFailure)
    pm.installed = original.copy(signatures = original.signatures.reversed())
    scope.validate(policy)
    for (invalid in listOf(original.copy(sharedUserId = "shared"),
                           original.copy(signatures = emptyList()),
                           original.copy(applicationInfo = pm.launcher.copy(enabled = false)))) {
        pm.installed = invalid
        check(rows().isEmpty() && runCatching { scope.validate(policy) }.isFailure)
    }
    pm.installed = original
    for (owners in listOf(arrayOf(name, "other.app"), arrayOf("other.app"), null)) {
        pm.owners = owners
        check(rows().isEmpty() && runCatching { scope.validate(policy) }.isFailure)
    }
    pm.owners = arrayOf(name)
    for (uid in listOf(10124, 1000, 110123)) {
        pm.launcher = original.applicationInfo.copy(uid = uid)
        pm.installed = original.copy(applicationInfo = pm.launcher)
        check(rows().isEmpty())
    }
}
''',
}


def main():
    # Use the same offline compiler as scripts/test-android-recovery.sh.
    home = Path(os.environ.get('GRADLE_USER_HOME', Path.home() / '.gradle'))
    lib, = home.glob('wrapper/dists/gradle-9.3.1-bin/*/gradle-9.3.1/lib')
    stdlib, = lib.glob('kotlin-stdlib-[0-9]*.jar')
    with tempfile.TemporaryDirectory() as work:
        for name, body in STUBS.items():
            (Path(work) / f'{name}.kt').write_text(body, encoding='utf-8')
        subprocess.run(['java', '-cp', str(lib / '*'), 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
                        '-no-stdlib', '-no-reflect', '-cp', stdlib, '-d', work, SOURCE,
                        *Path(work).glob('*.kt')], check=True)
        subprocess.run(['java', '-cp', work + os.pathsep + str(stdlib), 'app.velum.ScopeTestKt', work],
                       check=True)
        print('PASS: AppScope')


if __name__ == '__main__':
    main()
