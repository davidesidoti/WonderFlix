package it.wonderflix.tv.player

import androidx.annotation.OptIn
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.decoder.ffmpeg.FfmpegLibrary
import androidx.media3.exoplayer.DefaultRenderersFactory

/**
 * Audio decodificato dall'app (FFmpeg) dove il telefono non ha un suo decoder: molti non leggono
 * Dolby e DTS, che sono quasi tutta la libreria. I decoder del telefono vengono comunque prima.
 */
@OptIn(UnstableApi::class)
object SoftwareAudio {
    const val RENDERER_MODE = DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON

    /** Vuoto se la libreria nativa non si carica: allora converte il server, come prima. */
    val mimeTypes: List<String> by lazy {
        listOf(MimeTypes.AUDIO_AC3, MimeTypes.AUDIO_E_AC3, MimeTypes.AUDIO_DTS)
            .filter(FfmpegLibrary::supportsFormat)
    }
}
