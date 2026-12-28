package it.wonderflix.tv.offline

import android.content.Context
import com.bbflight.background_downloader.BDPlugin
import com.bbflight.background_downloader.DownloadTaskRunner
import com.bbflight.background_downloader.TaskRunner
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import org.json.JSONObject

/**
 * Quello che manca a `background_downloader` per file da molti GB. Lo chiama
 * `DownloadTaskRunner`, modificato da `BackgroundDownloadFix` in `build.gradle.kts`: vale così anche
 * ad app chiusa, quando il codice Dart non gira. Gli errori lanciati qui li legge
 * `offlineFailureFrom` in `background_offline_transfer.dart`.
 */
object DownloadGuard {
    /** Gli ultimi byte possono non essere arrivati al disco. Come `unsureBytes` in Dart. */
    private const val UNSURE_BYTES = 16L shl 20

    /**
     * Il file parziale ha il nome del download, non uno a caso: dopo un riavvio si sa di chi è.
     * [current] è quello di una ripresa, che resta.
     */
    @JvmStatic
    fun tempPath(runner: DownloadTaskRunner, current: String): String =
        current.ifEmpty { ownFile(runner)?.path ?: "" }

    private fun ownFile(runner: DownloadTaskRunner): File? =
        runner.context.appContext
            // Le preferenze predefinite, dove il pacchetto tiene la sua configurazione.
            .getSharedPreferences("${runner.context.appContext.packageName}_preferences", Context.MODE_PRIVATE)
            .getString(BDPlugin.keyConfigTempFilePath, null)
            ?.takeIf { it.isNotEmpty() }
            ?.let { File(it, runner.context.task.taskId) }

    /**
     * Il pacchetto segna i byte solo quando un download si ferma da sé. Se il processo è stato chiuso
     * di colpo il file ne ha di più: qui si dice da dove riprendere, 0 se vale quello che sa lui.
     */
    @JvmStatic
    fun ownBytes(runner: DownloadTaskRunner): Long {
        val file = ownFile(runner) ?: return 0
        val saved = runner.context.getInputString(TaskRunner.keyResumeDataData)
        if (!saved.isNullOrEmpty() && File(saved).name != file.name) return 0
        val known = runner.context.getInputLong(TaskRunner.keyStartByte, 0)
        val sure = file.length() - UNSURE_BYTES
        if (sure <= known || sure <= 0 || sure >= totalBytes(runner)) return 0
        return try {
            RandomAccessFile(file, "rw").use { it.setLength(sure) }
            sure
        } catch (_: IOException) {
            0
        }
    }

    /**
     * Prima che il pacchetto usi la risposta. [connection] è null quando la coroutine riprende.
     * Lanciare qui lascia stare i byte già scaricati.
     */
    @JvmStatic
    fun checkResponse(runner: DownloadTaskRunner, connection: HttpURLConnection?) {
        when (connection?.responseCode ?: return) {
            // Riprovare con lo stesso token è inutile: l'errore deve arrivare subito all'app.
            401, 403 -> stopRetrying(runner)
            404 -> {
                stopRetrying(runner)
                throw IOException("wonderflix: notFound")
            }
            206 -> {
                val total = connection.getHeaderField("Content-Range")?.substringAfterLast('/')?.toLongOrNull()
                if (total != null) checkTotal(runner, total)
            }
            200 -> {
                // La pagina di una rete da sbloccare o di manutenzione prenderebbe il posto dei byte.
                val length = connection.contentLengthLong
                val page = connection.contentType?.startsWith("text/html", ignoreCase = true) == true
                if (page || (length != totalBytes(runner) && connection.getHeaderField("Last-Modified") == null)) {
                    throw IOException("wonderflix: network")
                }
                if (length >= 0) checkTotal(runner, length)
            }
        }
    }

    private fun checkTotal(runner: DownloadTaskRunner, total: Long) {
        if (total == totalBytes(runner)) return
        stopRetrying(runner)
        throw IOException("wonderflix: changed")
    }

    private fun stopRetrying(runner: DownloadTaskRunner) {
        runner.task = runner.task.copyWith(retries = 0, retriesRemaining = 0)
    }

    /** Vedi `_TaskInfo` in Dart. */
    private fun totalBytes(runner: DownloadTaskRunner): Long = JSONObject(runner.context.task.metaData).getLong("total")
}
