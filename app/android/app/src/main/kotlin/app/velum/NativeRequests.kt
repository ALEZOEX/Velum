package app.velum

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.Executors

/** Main-thread callbacks belong to one attached Flutter engine. */
internal class NativeRequests private constructor(
    private val limit: Int,
    private val failure: String,
    private val execute: (String) -> String?,
) {
    companion object {
        fun geodata(directory: String) = NativeRequests(256, "Не удалось проверить или обновить геобазы.") {
            VpnEngine.geodata(directory, it.toByteArray())
        }

        fun geodataImport(directory: String) = NativeRequests(GeoImport.MAX_ENVELOPE,
            "Не удалось установить геобазу из файла.") {
            VpnEngine.importGeodata(directory, GeoImport.request(it))
        }

        fun wireGuard() = NativeRequests(WireGuardImport.MAX_ENVELOPE,
            "Проверьте .conf, ключи, IP пира и DNS внутри AllowedIPs.") { body ->
            val config = JSONObject(body).get("config") as String
            val endpoint = WireGuardImport.validate(config, VpnEngine::wireGuardEndpoint)
            JSONObject().put("endpoint", endpoint).toString()
        }
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pending: MethodChannel.Result? = null

    fun request(arguments: Any?, reply: MethodChannel.Result) {
        val body = arguments as? String
        if (body == null || body.length !in 2..limit) {
            reply.error("vpn_error", failure, null)
            return
        }
        if (pending != null || worker.isShutdown) {
            reply.error("vpn_error", "Дождитесь завершения предыдущей проверки.", null)
            return
        }
        pending = reply
        worker.execute {
            val result = runCatching {
                if (VpnEngine.loaded) execute(body) else null
            }.getOrNull()
            main.post { finish(result) }
        }
    }

    private fun finish(result: String?) {
        val reply = pending ?: return
        pending = null
        if (result != null) reply.success(result)
        else reply.error("vpn_error", failure, null)
    }

    fun close() {
        // A bounded native request can outlive the Activity. Drop its reply
        // now so a later completion cannot call a detached Flutter engine.
        worker.shutdownNow()
        val reply = pending
        pending = null
        reply?.error("vpn_error", "Запрос отменён.", null)
    }
}
