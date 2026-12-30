package app.velum

import java.io.DataInputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.security.MessageDigest
import java.util.zip.ZipFile

internal object UpdatePolicy {
    private const val MAX_SIZE = 160L * 1024 * 1024
    private val digestPattern = Regex("[0-9a-f]{64}")
    private val versionPattern = Regex(
        """(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-(alpha|beta)\.(0|[1-9]\d{0,8})(?:-preview\.(0|[1-9]\d{0,8}))?)?""",
    )

    fun abi(supported: Array<String>): String =
        requireNotNull(supported.firstOrNull { it == "arm64-v8a" || it == "x86_64" })

    private fun versionParts(name: String): List<Int> {
        require(name.length <= 64)
        val fields = requireNotNull(versionPattern.matchEntire(name)).groupValues
        val stage = when (fields[4]) {
            "alpha" -> 0
            "beta" -> 1
            else -> 2
        }
        return listOf(
            fields[1].toInt(), fields[2].toInt(), fields[3].toInt(),
            stage, fields[5].ifEmpty { "0" }.toInt(),
            // Every preview precedes its corresponding full release.
            fields[6].toIntOrNull() ?: Int.MAX_VALUE,
        )
    }

    fun checkVersion(current: String, currentCode: Long, target: String, targetCode: Long) {
        require(currentCode > 0 && targetCode > currentCode)
        val old = versionParts(current)
        val new = versionParts(target)
        // Only existing preview installations can receive previews.
        require(old.last() != Int.MAX_VALUE || new.last() == Int.MAX_VALUE)
        // Stable installations follow stable releases even when the base version increases.
        require('-' in current || '-' !in target)
        val difference = requireNotNull(old.indices.firstOrNull { old[it] != new[it] })
        require(new[difference] > old[difference])
    }

    fun hex(bytes: ByteArray): String = bytes.joinToString("") {
        (it.toInt() and 0xff).toString(16).padStart(2, '0')
    }

    fun checkedFile(cache: File, size: Long, sha256: String): File {
        require(size in 1..MAX_SIZE && digestPattern.matches(sha256))
        val directory = cache.toPath().resolve("velum-updates")
        val path = directory.resolve("candidate.apk")
        require(Files.isDirectory(directory, NOFOLLOW_LINKS))
        require(Files.isRegularFile(path, NOFOLLOW_LINKS) && Files.size(path) == size)
        val hash = MessageDigest.getInstance("SHA-256")
        Files.newInputStream(path, NOFOLLOW_LINKS).use { input ->
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                total += count
                require(total <= size)
                hash.update(buffer, 0, count)
            }
            require(total == size && hex(hash.digest()) == sha256)
        }
        return path.toFile()
    }

    fun checkLibraries(file: File, abi: String) {
        val missing = mutableSetOf("libvelum.so", "libflutter.so", "libapp.so")
        val prefix = "lib/$abi/"
        val machine = when (abi) {
            "arm64-v8a" -> 183
            "x86_64" -> 62
            else -> throw IllegalArgumentException()
        }
        val header = ByteBuffer.allocate(64).order(ByteOrder.LITTLE_ENDIAN)
        ZipFile(file).use { zip ->
            require(zip.getEntry("assets/flutter_assets/kernel_blob.bin") == null)
            val entries = zip.entries()
            while (entries.hasMoreElements()) {
                val entry = entries.nextElement()
                if (entry.isDirectory || !entry.name.startsWith("lib/")) continue
                require(entry.name.startsWith(prefix))
                val name = entry.name.removePrefix(prefix)
                require('/' !in name && name.endsWith(".so") && entry.size >= 64)
                DataInputStream(zip.getInputStream(entry)).use { it.readFully(header.array()) }
                // ELF64, little-endian, shared object for the advertised architecture.
                require(header.getInt(0) == 0x464c457f && header.getShort(4).toInt() == 0x0102)
                require(header.get(6).toInt() == 1 && header.getShort(16).toInt() == 3)
                require(header.getShort(18).toInt() == machine)
                missing.remove(name)
            }
        }
        require(missing.isEmpty())
    }
}
