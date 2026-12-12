package app.velum

import android.content.Context
import android.util.AtomicFile
import java.io.File

/**
 * Last accepted request for sticky restarts and system Always-on starts.
 * Same private, credential-encrypted storage boundary as Flutter profiles.
 * No Intent, external storage, OS backup, crash report or log receives a URI.
 */
internal class LastSession(context: Context) {
    private val file = AtomicFile(File(context.noBackupFilesDir, "vpn-session.json"))
    fun read(): String? = if (file.exists()) file.readFully().decodeToString() else null
    fun save(body: String) {
        val out = file.startWrite()
        try {
            out.write(body.toByteArray())
            file.finishWrite(out)
        } catch (e: Exception) {
            file.failWrite(out)
            throw e
        }
    }
    fun clear() { file.delete() }
}
