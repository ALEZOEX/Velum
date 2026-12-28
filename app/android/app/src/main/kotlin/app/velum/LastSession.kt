package app.velum

import android.content.Context
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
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
    private val draft = File(file.baseFile.path + ".pending")
    private val backup = File(file.baseFile.path + ".bak")

    override fun read(): String? {
        // A killed worker may leave an unpublished draft. This is the only
        // read path for restore and runs on the same worker as stage/publish.
        discard()
        val stream = try {
            file.openRead()
        } catch (e: FileNotFoundException) {
            // openRead also handles AtomicFile's legacy backup on older devices.
            if (file.baseFile.exists() || backup.exists()) throw e
            return null
        }
        return stream.use {
            // A remaining legacy backup can supersede the base file on the next open.
            check(!backup.exists())
            readSessionBody(it, it.channel.size())
        }
    }

    override fun stage(body: String): String? {
        val flags = OsConstants.O_WRONLY or OsConstants.O_CREAT or OsConstants.O_EXCL
        val fd = Os.open(draft.path, flags, OsConstants.S_IRUSR or OsConstants.S_IWUSR)
        try {
            val bytes = body.toByteArray()
            var offset = 0
            while (offset < bytes.size) {
                val count = Os.write(fd, bytes, offset, bytes.size - offset)
                check(count > 0)
                offset += count
            }
            Os.fsync(fd)
        } finally {
            Os.close(fd)
        }
        return draft.inputStream().use { readSessionBody(it, it.channel.size()) }
    }

    override fun publish() {
        Os.rename(draft.path, file.baseFile.path)
    }

    override fun discard() {
        try {
            // The public Android API exposes remove(), which can also delete
            // empty directories. Only a regular file can be a staged request.
            check(OsConstants.S_ISREG(Os.lstat(draft.path).st_mode))
            Os.remove(draft.path)
        } catch (e: ErrnoException) {
            if (e.errno != OsConstants.ENOENT) throw e
        }
    }

    override fun clear() {
        try {
            file.delete()
            check(!file.baseFile.exists() && !backup.exists())
        } finally {
            discard()
        }
    }
}
