package app.velum

import android.content.Context
import android.util.AtomicFile
import java.io.File

/**
 * Last accepted request for sticky restarts and system Always-on starts.
 * Same private, credential-encrypted storage boundary as Flutter profiles.
 * No Intent, external storage, OS backup, crash report or log receives a URI.
 */
internal class LastSession(context: Context) : SessionStorage {
    private val file = AtomicFile(File(context.noBackupFilesDir, "vpn-session.json"))
    fun exists(): Boolean = file.baseFile.isFile
    override fun read(): String = file.readFully().decodeToString(throwOnInvalidSequence = true)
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
