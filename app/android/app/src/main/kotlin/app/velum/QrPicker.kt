package app.velum

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** One user-selected document, no durable URI grant or private image copy. */
internal class QrPicker(private val resolver: ContentResolver) {
    companion object {
        const val REQUEST = 103
        private val formats = arrayOf("image/png", "image/jpeg", "image/webp")
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pending: MethodChannel.Result? = null
    private var reading: CancellationSignal? = null

    fun open(activity: Activity, reply: MethodChannel.Result) {
        if (pending != null || reading != null || worker.isShutdown) {
            reply.error("qr_busy", null, null)
            return
        }
        pending = reply
        val pick = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
            putExtra(Intent.EXTRA_MIME_TYPES, formats)
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
        }
        try {
            activity.startActivityForResult(pick, REQUEST)
        } catch (_: Exception) {
            fail()
        }
    }

    fun selected(resultCode: Int, data: Intent?) {
        val reply = pending ?: return
        if (reading != null) return
        if (resultCode == Activity.RESULT_CANCELED) {
            pending = null
            reply.success(null)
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
            val text = runCatching { decode(uri, signal) }.getOrNull()
            main.post {
                main.removeCallbacks(timeout)
                reading = null
                if (text == null) {
                    fail()
                } else {
                    val current = pending
                    pending = null
                    current?.success(text)
                }
            }
        }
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
        val reply = pending
        pending = null
        reply?.error("qr_invalid", null, null)
    }

    fun close() {
        reading?.cancel()
        worker.shutdownNow()
        val reply = pending
        pending = null
        reply?.success(null)
    }
}
