package app.velum

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Main-thread callbacks belong to one attached Flutter engine. */
internal class GeoRequests(private val directory: String) {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pending: MethodChannel.Result? = null

    fun request(arguments: Any?, reply: MethodChannel.Result) {
        val body = arguments as? String
        if (body == null || body.length !in 2..256) {
            reply.error("vpn_error", "Некорректный запрос геобаз.", null)
            return
        }
        if (pending != null || worker.isShutdown) {
            reply.error("vpn_error", "Дождитесь завершения запроса геобаз.", null)
            return
        }
        pending = reply
        worker.execute {
            val result = runCatching {
                if (VpnEngine.loaded) VpnEngine.geodata(directory, body.toByteArray()) else null
            }.getOrNull()
            main.post { finish(result) }
        }
    }

    private fun finish(result: String?) {
        val reply = pending ?: return
        pending = null
        if (result != null) reply.success(result)
        else reply.error("vpn_error", "Не удалось проверить или обновить геобазы.", null)
    }

    fun close() {
        // A bounded native request can outlive the Activity. Drop its reply
        // now so a later completion cannot call a detached Flutter engine.
        worker.shutdownNow()
        val reply = pending
        pending = null
        reply?.error("vpn_error", "Запрос геобаз отменён.", null)
    }
}
