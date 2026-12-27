package app.velum

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.security.MessageDigest

@Suppress("DEPRECATION")
internal object UpdateArchive {
    private const val PACKAGE = "app.velum"
    private const val SIGNER = "e28cb6cd9c340531054bf448d7b60dc70228ff995283c3494a5d600bab9d5a8d"

    fun abi(): String = UpdatePolicy.abi(Build.SUPPORTED_ABIS)

    private val flags: Int
        get() = if (Build.VERSION.SDK_INT >= 28) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            PackageManager.GET_SIGNATURES
        }

    fun supported(context: Context): Boolean = try {
        require(context.packageName == PACKAGE)
        abi()
        checkRelease(context.packageManager.getPackageInfo(PACKAGE, flags))
        true
    } catch (_: Exception) {
        false
    }

    // The installer must also hash the bytes copied into its own session.
    fun verify(context: Context, version: String, abi: String, size: Long, sha256: String): File {
        try {
            require(context.packageName == PACKAGE && abi == this.abi())
            val file = UpdatePolicy.checkedFile(context.cacheDir, size, sha256)
            val manager = context.packageManager
            val installed = manager.getPackageInfo(PACKAGE, flags)
            val candidate = requireNotNull(manager.getPackageArchiveInfo(file.path, flags))
            checkRelease(installed)
            val app = checkRelease(candidate)
            require(candidate.versionName == version && candidate.splitNames.isNullOrEmpty())
            UpdatePolicy.checkVersion(
                requireNotNull(installed.versionName), code(installed), version, code(candidate),
            )
            checkStandalone(manager, app, file)
            UpdatePolicy.checkLibraries(file, abi)
            return file
        } catch (_: Exception) {
            throw IllegalArgumentException("Invalid update archive")
        }
    }

    private fun code(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()

    private fun checkRelease(info: PackageInfo): ApplicationInfo {
        require(info.packageName == PACKAGE)
        val app = requireNotNull(info.applicationInfo)
        val forbidden = ApplicationInfo.FLAG_DEBUGGABLE or ApplicationInfo.FLAG_TEST_ONLY
        require(app.flags and forbidden == 0)
        val signatures = if (Build.VERSION.SDK_INT >= 28) {
            info.signingInfo?.apkContentsSigners
        } else {
            info.signatures
        }
        val signer = requireNotNull(signatures?.singleOrNull())
        val digest = MessageDigest.getInstance("SHA-256").digest(signer.toByteArray())
        require(UpdatePolicy.hex(digest) == SIGNER)
        return app
    }

    // A base APK can have no splitNames yet still require other APKs.
    private fun checkStandalone(manager: PackageManager, app: ApplicationInfo, file: File) {
        app.sourceDir = file.path
        app.publicSourceDir = file.path
        val assets = manager.getResourcesForApplication(app).assets
        assets.openXmlResourceParser("AndroidManifest.xml").use { xml ->
            while (xml.next() != XmlPullParser.END_DOCUMENT) {
                if (xml.eventType != XmlPullParser.START_TAG) continue
                require(xml.name != "uses-split")
                if (xml.name != "manifest" && xml.name != "application") continue
                for (i in 0 until xml.attributeCount) {
                    when (xml.getAttributeName(i)) {
                        "split", "configForSplit", "requiredSplitTypes" ->
                            require(xml.getAttributeValue(i).isNullOrEmpty())
                        "isSplitRequired", "isFeatureSplit" ->
                            require(!xml.getAttributeBooleanValue(i, true))
                    }
                }
            }
        }
    }
}
