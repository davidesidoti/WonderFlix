package it.wonderflix.tv.player

import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory

/** Sulla TV niente decoder in più: Dolby e DTS passano alla TV o all'impianto. */
@OptIn(UnstableApi::class)
object SoftwareAudio {
    const val RENDERER_MODE = DefaultRenderersFactory.EXTENSION_RENDERER_MODE_OFF
    val mimeTypes: List<String> = emptyList()
}
