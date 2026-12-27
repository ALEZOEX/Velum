package app.velum

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.MethodChannel
import java.io.InputStream
import java.util.concurrent.Executors

/** One local document at a time. Never persist URI grants or cache private files. */
internal class LocalDocumentPicker(private val resolver: ContentResolver) {
    enum class Kind(val request: Int, val busy: String, val code: String) {
        QR(103, "qr_busy", "qr_invalid"),
        WIREGUARD(105, "wireguard_busy", "wireguard_invalid"),
        GEO(106, "geo_busy", "geo_invalid"),
        PROFILES(107, "profiles_busy", "profiles_invalid")
    }

    companion object {
        private val formats = arrayOf("image/png", "image/jpeg", "image/webp")
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private class Pending(val kind: Kind, val reply: MethodChannel.Result)
    private var pending: Pending? = null
    private var reading: CancellationSignal? = null

    fun open(activity: Activity, kind: Kind, reply: MethodChannel.Result) {
        if (pending != null || reading != null || worker.isShutdown) {
            reply.error(kind.busy, null, null)
            return
        }
        pending = Pending(kind, reply)
        val pick = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            // Providers often use application/octet-stream for .conf.
            type = if (kind == Kind.QR) "image/*" else "*/*"
            if (kind == Kind.QR) putExtra(Intent.EXTRA_MIME_TYPES, formats)
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
        }
        try {
            activity.startActivityForResult(pick, kind.request)
        } catch (_: Exception) {
            fail()
        }
    }

    fun selected(requestCode: Int, resultCode: Int, data: Intent?) {
        val request = pending ?: return
        if (reading != null || request.kind.request != requestCode) return
        if (resultCode == Activity.RESULT_CANCELED) {
            pending = null
            request.reply.success(null)
            return
        }
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null ||
            uri.scheme != ContentResolver.SCHEME_CONTENT || uri.authority.isNullOrBlank() ||
            data.clipData != null) {
            fail()
            return
        }
        val signal = CancellationSignal()
        reading = signal
        val timeout = Runnable {
            signal.cancel()
            fail()
        }
        main.postDelayed(timeout, 15_000)
        worker.execute {
            val value: Any? = runCatching {
                when (request.kind) {
                    Kind.QR -> decode(uri, signal)
                    Kind.WIREGUARD -> readFile(uri, signal, WireGuardImport::read)
                    Kind.GEO -> readFile(uri, signal, GeoImport::read)
                    Kind.PROFILES -> readFile(uri, signal, ProfileImport::read)
                }
            }.getOrNull()
            main.post {
                main.removeCallbacks(timeout)
                reading = null
                if (pending !== request) return@post
                if (value == null) {
                    fail()
                } else {
                    pending = null
                    request.reply.success(value)
                }
            }
        }
    }

    private fun <T> readFile(uri: Uri, signal: CancellationSignal, read: (InputStream, Long) -> T): T =
        requireNotNull(resolver.openAssetFileDescriptor(uri, "r", signal)).use { file ->
            val info = Os.fstat(file.fileDescriptor)
            // A pipe can keep a worker blocked indefinitely. Reject streams
            // and slices, and verify the actual size before any allocation.
            require(OsConstants.S_ISREG(info.st_mode) && file.startOffset == 0L && file.length == info.st_size)
            file.createInputStream().use { input ->
                val value = read(input, info.st_size)
                // A provider with a declared length can hide growth at EOF.
                require(Os.fstat(file.fileDescriptor).st_size == info.st_size)
                value
            }.also { signal.throwIfCanceled() }
        }

    private fun decode(uri: Uri, signal: CancellationSignal): String {
        val buffer = requireNotNull(resolver.openAssetFileDescriptor(uri, "r", signal)).use { file ->
            val length = file.length
            file.createInputStream().use { QrDecoder.read(it, length) }
        }
        signal.throwIfCanceled()
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(buffer, 0, buffer.size, bounds)
        require(bounds.outMimeType in formats)
        val options = BitmapFactory.Options().apply {
            inSampleSize = QrDecoder.sampleSize(bounds.outWidth, bounds.outHeight)
            inScaled = false
        }
        val bitmap = requireNotNull(BitmapFactory.decodeByteArray(buffer, 0, buffer.size, options))
        val width = bitmap.width
        val height = bitmap.height
        val pixels = try {
            require(QrDecoder.sampleSize(width, height) == 1)
            IntArray(width * height).also { bitmap.getPixels(it, 0, width, 0, 0, width, height) }
        } finally {
            bitmap.recycle()
        }
        signal.throwIfCanceled()
        return QrDecoder.decode(width, height, pixels)
    }

    private fun fail() {
        val request = pending ?: return
        pending = null
        request.reply.error(request.kind.code, null, null)
    }

    fun close() {
        reading?.cancel()
        worker.shutdownNow()
        val request = pending
        pending = null
        request?.reply?.success(null)
    }
}
