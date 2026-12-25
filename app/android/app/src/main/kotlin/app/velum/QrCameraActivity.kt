package app.velum

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.ImageFormat
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.ImageReader
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Size
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

/** Non-exported, foreground-only scan. The result still needs user confirmation in Flutter. */
class QrCameraActivity : Activity(), TextureView.SurfaceTextureListener {
    companion object { const val REQUEST = 104 }

    private lateinit var preview: TextureView
    private val main = Handler(Looper.getMainLooper())
    private val worker = HandlerThread("velum-qr")
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var output: Surface? = null
    private var frames: ImageReader? = null
    private var previewSize: Size? = null
    private var sensorOrientation = 0
    private var active = false
    // Only the main thread advances the epoch. Queued frame callbacks also read it.
    @Volatile private var epoch = 0

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        worker.start()
        preview = TextureView(this).also { it.surfaceTextureListener = this }
        val pad = (resources.displayMetrics.density * 16).toInt()
        setContentView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            fitsSystemWindows = true
            setPadding(pad, pad * 3, pad, pad * 3)
            setBackgroundColor(Color.rgb(20, 12, 32))
            addView(TextView(context).apply {
                text = "Наведите камеру на один QR-код"
                textSize = 20f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
                setPadding(0, 0, 0, pad)
            })
            addView(preview, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(Button(context).apply {
                text = "Отмена"
                minimumHeight = pad * 3
                setOnClickListener { finish() }
            }, -1, -2)
        })
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), REQUEST)
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code != REQUEST) return
        if (results.firstOrNull() != PackageManager.PERMISSION_GRANTED) unavailable(epoch) else startPreview()
    }

    override fun onResume() {
        super.onResume()
        active = true
        startPreview()
    }

    private fun unavailable(id: Int) {
        if (id == epoch && !isFinishing && !isDestroyed) {
            setResult(RESULT_FIRST_USER)
            finish()
        }
    }

    private fun startPreview() {
        val texture = preview.surfaceTexture ?: return
        if (!active || isFinishing || frames != null ||
            checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) return
        val id = ++epoch
        try {
            val manager = getSystemService(CameraManager::class.java)
            val camera = manager.cameraIdList.first {
                manager.getCameraCharacteristics(it)[CameraCharacteristics.LENS_FACING] == CameraCharacteristics.LENS_FACING_BACK
            }
            val info = manager.getCameraCharacteristics(camera)
            val formats = requireNotNull(info[CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP])
            val supported = formats.getOutputSizes(SurfaceTexture::class.java).toSet()
            val size = formats.getOutputSizes(ImageFormat.YUV_420_888)
                .filter { it in supported && it.width in 320..1280 && it.height in 240..960 }
                .maxBy { it.width * it.height }
            sensorOrientation = requireNotNull(info[CameraCharacteristics.SENSOR_ORIENTATION])
            previewSize = size
            texture.setDefaultBufferSize(size.width, size.height)
            fitPreview()
            val target = Surface(texture)
            output = target
            val reader = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 2)
            frames = reader
            val handler = Handler(worker.looper)
            var next = 0L
            reader.setOnImageAvailableListener({ source ->
                if (epoch != id) return@setOnImageAvailableListener
                // Keep at most one frame in decode. Never store a camera frame.
                val result = runCatching {
                    source.acquireLatestImage()?.use { frame ->
                        val now = SystemClock.elapsedRealtime()
                        if (epoch != id || now < next) return@use null
                        next = now + 300
                        val y = frame.planes[0]
                        QrDecoder.camera(frame.width, frame.height, y.rowStride, y.buffer)
                    }
                }.getOrNull()
                if (result != null && epoch == id) main.post {
                    if (epoch == id && active && !isFinishing) {
                        setResult(RESULT_OK, Intent().putExtra("code", result))
                        finish()
                    }
                }
            }, handler)
            val focus = info[CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES]
                ?.contains(CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE) == true
            manager.openCamera(camera, object : CameraDevice.StateCallback() {
                override fun onOpened(value: CameraDevice) {
                    if (epoch != id || !active || isFinishing) {
                        value.close()
                        return
                    }
                    device = value
                    capture(id, value, listOf(target, reader.surface), focus)
                }
                override fun onDisconnected(value: CameraDevice) {
                    value.close()
                    unavailable(id)
                }
                override fun onError(value: CameraDevice, error: Int) = onDisconnected(value)
            }, main)
        } catch (_: Exception) {
            unavailable(id)
        }
    }

    @Suppress("DEPRECATION")
    private fun capture(id: Int, value: CameraDevice, targets: List<Surface>, focus: Boolean) {
        try {
            val request = value.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                targets.forEach { addTarget(it) }
                if (focus) set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
            }.build()
            value.createCaptureSession(targets, object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(current: CameraCaptureSession) {
                    if (epoch != id || !active || isFinishing) {
                        current.close()
                        return
                    }
                    session = current
                    try { current.setRepeatingRequest(request, null, main) }
                    catch (_: Exception) { unavailable(id) }
                }
                override fun onConfigureFailed(current: CameraCaptureSession) {
                    current.close()
                    unavailable(id)
                }
            }, main)
        } catch (_: Exception) { unavailable(id) }
    }

    // TextureView accounts for the sensor's mounting rotation, but stretches
    // the buffer to its bounds. Fit the full image so the decoded area is visible.
    private fun fitPreview() {
        val size = previewSize ?: return
        val w = preview.width.toFloat()
        val h = preview.height.toFloat()
        if (w <= 0 || h <= 0) return
        val angle = (preview.display?.rotation ?: Surface.ROTATION_0) * 90
        val rotated = (sensorOrientation - angle) % 180 != 0
        val sourceW = (if (rotated) size.height else size.width).toFloat()
        val sourceH = (if (rotated) size.width else size.height).toFloat()
        val scale = minOf(w / sourceW, h / sourceH)
        val sideways = angle % 180 != 0
        preview.setTransform(Matrix().apply {
            setRotate(-angle.toFloat(), w / 2, h / 2)
            postScale(sourceW * scale / (if (sideways) h else w),
                sourceH * scale / (if (sideways) w else h), w / 2, h / 2)
        })
    }

    private fun release() {
        epoch++
        session?.close()
        session = null
        device?.close()
        device = null
        output?.release()
        output = null
        frames?.let { reader ->
            reader.setOnImageAvailableListener(null, null)
            // Closing a reader invalidates in-flight native plane buffers.
            Handler(worker.looper).post { reader.close() }
        }
        frames = null
    }

    private fun stopPreview() {
        active = false
        release()
    }

    override fun finish() {
        // Cancel, error and success can all precede onPause.
        stopPreview()
        super.finish()
    }
    override fun onPause() {
        stopPreview()
        super.onPause()
    }
    override fun onDestroy() {
        stopPreview()
        worker.quitSafely()
        super.onDestroy()
    }
    override fun onSurfaceTextureAvailable(texture: SurfaceTexture, width: Int, height: Int) = startPreview()
    override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, width: Int, height: Int) = fitPreview()
    override fun onSurfaceTextureUpdated(texture: SurfaceTexture) {}
    override fun onSurfaceTextureDestroyed(texture: SurfaceTexture): Boolean {
        release()
        return true
    }
}
