package app.velum

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.io.FileNotFoundException

/**
 * Last accepted request for sticky restarts and system Always-on starts.
 * Same private, credential-encrypted storage boundary as Flutter profiles.
 * No Intent, external storage, OS backup, crash report or log receives a URI.
 */
internal class LastSession(context: Context) : SessionStorage {
    private val file = AtomicFile(File(context.noBackupFilesDir, "vpn-session.json"))
    override fun read(): String? {
        val stream = try {
            file.openRead()
        } catch (e: FileNotFoundException) {
            // openRead also handles AtomicFile's legacy backup on older devices.
            if (file.baseFile.exists() || File(file.baseFile.path + ".bak").exists()) throw e
            return null
        }
        return stream.use { readSessionBody(it, it.channel.size()) }
    }
    override fun save(body: String) {
        val out = file.startWrite()
        try {
            out.write(body.toByteArray())
            file.finishWrite(out)
        } catch (e: Exception) {
            file.failWrite(out)
            throw e
        }
    }
    override fun clear() { file.delete() }
}
