package app.velum

import java.io.File
import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

fun main() {
    fun rejects(block: () -> Unit) {
        check(runCatching(block).exceptionOrNull() is IllegalArgumentException)
    }

    val arm = "arm64-v8a"
    val x64 = "x86_64"
    check(UpdatePolicy.abi(arrayOf("armeabi-v7a", x64, arm)) == x64)
    check(UpdatePolicy.abi(arrayOf(arm, x64)) == arm)
    rejects { UpdatePolicy.abi(arrayOf("x86")) }

    val current = "0.1.0-alpha.6"
    for (offset in listOf(2000L, 4000L)) {
        UpdatePolicy.checkVersion("$current-preview.12", 15013 + offset, "0.1.0-beta.1", 25000 + offset)
        UpdatePolicy.checkVersion("0.1.0-alpha.5", 10000 + offset, "0.1.0-beta.1", 25000 + offset)
        rejects { UpdatePolicy.checkVersion("0.1.0-beta.1", 25000 + offset, "$current-preview.12", 30000 + offset) }
    }
    fun update(target: String, code: Long = 24001) =
        UpdatePolicy.checkVersion(current, 24000, target, code)
    UpdatePolicy.checkVersion("$current-preview.5", 23004, current, 24000)
    for (name in listOf("0.1.0-alpha.10", "0.1.0-beta.1", "0.1.0", "0.2.0-alpha.1")) {
        update(name)
    }
    for (name in listOf(current, "0.1.0-alpha.5", "0.1.0-alpha.7-preview.1", "0.1.00", "0.1.1+1")) {
        rejects { update(name) }
    }
    rejects { update("0.1.1", 24000) }
    rejects { update("0.1.1", 23999) }
    rejects { UpdatePolicy.checkVersion("0.1.0", 1, "0.1.0-beta.2", 2) }
    for (name in listOf("0.1.1-alpha.1", "0.2.0-beta.1")) {
        rejects { UpdatePolicy.checkVersion("0.1.0", 1, name, 2) }
    }
    UpdatePolicy.checkVersion("0.1.0", 1, "0.1.1", 2)

    val preview = "$current-preview.9"
    val next = "$current-preview.10"
    UpdatePolicy.checkVersion(preview, 9, next, 10)
    UpdatePolicy.checkVersion(next, 10, current, 11)
    UpdatePolicy.checkVersion(next, 10, "0.1.0-alpha.7-preview.1", 11)
    UpdatePolicy.checkVersion(next, 10, "0.1.0-beta.1-preview.0", 11)
    UpdatePolicy.checkVersion("0.1.0-beta.1-preview.0", 11, "0.1.0-beta.1-preview.1", 12)
    UpdatePolicy.checkVersion("$current-preview.999999999", 1, current, 2)
    for (code in listOf(8L, 9L)) {
        rejects { UpdatePolicy.checkVersion(preview, 9, next, code) }
    }
    for (target in listOf(next, preview, "0.1.0-alpha.5-preview.99", "$current-preview.011",
                          "$current-preview.1000000000", "$current-preview.11+1")) {
        rejects { UpdatePolicy.checkVersion(next, 10, target, 11) }
    }
    for (installed in listOf(current, "0.1.0-beta.1", "0.1.0", "$current-preview.09", "0.1.0-preview.1")) {
        rejects { UpdatePolicy.checkVersion(installed, 1, "0.2.0-beta.1-preview.1", 2) }
    }

    val cache = Files.createTempDirectory("update-policy").toFile()
    try {
        val dir = File(cache, "velum-updates")
        check(dir.mkdir())
        val apk = File(dir, "candidate.apk")
        apk.writeText("abc")
        val digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        fun checked(size: Long = 3) = UpdatePolicy.checkedFile(cache, size, digest)
        check(checked() == apk)
        for (size in listOf(0L, 2L, 4L, 160L * 1024 * 1024 + 1)) rejects { checked(size) }
        rejects { UpdatePolicy.checkedFile(cache, 3, "0".repeat(64)) }
        val real = File(cache, "original")
        check(apk.renameTo(real))
        Files.createSymbolicLink(apk.toPath(), real.toPath())
        rejects { checked() }
        check(apk.delete() && real.renameTo(apk))
        check(dir.renameTo(real))
        Files.createSymbolicLink(dir.toPath(), real.toPath())
        rejects { checked() }
        check(dir.delete() && real.renameTo(dir))

        val libs = listOf("libvelum.so", "libflutter.so", "libapp.so").map { "lib/$arm/$it" }
        fun archive(names: List<String>, machine: Int = 183) {
            val header = byteArrayOf(0x7f, 69, 76, 70, 2, 1, 1).copyOf(64)
            header[16] = 3
            header[18] = machine.toByte()
            ZipOutputStream(apk.outputStream()).use { output ->
                for (name in names) {
                    output.putNextEntry(ZipEntry(name))
                    output.write(header)
                    output.closeEntry()
                }
            }
        }
        archive(libs)
        UpdatePolicy.checkLibraries(apk, arm)
        rejects { UpdatePolicy.checkLibraries(apk, x64) }
        for (lib in libs) {
            archive(libs - lib)
            rejects { UpdatePolicy.checkLibraries(apk, arm) }
        }
        archive(libs, machine = 62)
        rejects { UpdatePolicy.checkLibraries(apk, arm) }
        archive(libs.map { it.replace(arm, x64) }, machine = 62)
        UpdatePolicy.checkLibraries(apk, x64)
        archive(libs + "assets/flutter_assets/kernel_blob.bin")
        rejects { UpdatePolicy.checkLibraries(apk, arm) }
        archive(libs + "lib/$x64/libvelum.so")
        rejects { UpdatePolicy.checkLibraries(apk, arm) }
    } finally {
        cache.deleteRecursively()
    }
}
