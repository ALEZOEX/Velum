package app.velum

/** Main-thread lifecycle. A new surface or a resume gets a distinct preview. */
internal class QrCameraScan(
    private val release: () -> Unit,
    private val post: (Runnable) -> Unit,
    private val deliver: (String) -> Unit
) {
    private var foreground = false
    private var disposed = false
    @Volatile private var current: Preview? = null

    fun resume() { foreground = !disposed }

    fun open(): Preview? {
        if (!foreground || current != null) return null
        return Preview().also { current = it }
    }

    fun detach() {
        if (current == null) return
        current = null
        release()
    }

    fun pause() {
        foreground = false
        detach()
    }

    fun dispose() {
        disposed = true
        pause()
    }

    inner class Preview {
        val active get() = current === this

        // Only the serial camera worker owns these fields.
        private var next = 0L
        private var pending = false

        fun shouldDecode(now: Long): Boolean {
            if (!active || now < next) return false
            next = now + 300
            return true
        }

        fun onFrame(read: () -> String?) {
            if (!active || pending) return
            val result = runCatching(read).getOrNull() ?: return
            if (!active) return
            pending = true
            post(Runnable {
                if (active) {
                    dispose()
                    deliver(result)
                }
            })
        }
    }
}
