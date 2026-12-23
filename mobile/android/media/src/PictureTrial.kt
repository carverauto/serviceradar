package com.serviceradar.mobile.media

import android.content.Context
import android.os.Handler
import android.view.View
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.media3.exoplayer.video.VideoRendererEventListener

/** Throwaway: what the next player and view are made of. */
object PictureTrial {
    enum class SurfaceTime {
        /** As in the app: whichever comes first, the decoder or the surface. */
        NATURAL,

        /** The decoder starts without the surface and gets it later. */
        LATE,

        /** A decoder never changes its surface. A new one starts instead. */
        NEVER_CHANGED,
    }

    @Volatile var isSoftware = false

    @Volatile var isTexture = false

    @Volatile var surfaceTime = SurfaceTime.NATURAL

    @Volatile var shown: View? = null

    const val LATE_MS = 1500L
}

@UnstableApi
internal class TrialRenderers(context: Context) : DefaultRenderersFactory(context) {
    init {
        if (PictureTrial.isSoftware) {
            setMediaCodecSelector { type, isSecure, isTunneling ->
                MediaCodecUtil.getDecoderInfos(type, isSecure, isTunneling).filter { it.softwareOnly }
            }
        }
    }

    override fun buildVideoRenderers(
        context: Context,
        extensionRendererMode: Int,
        mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean,
        eventHandler: Handler,
        eventListener: VideoRendererEventListener,
        allowedVideoJoiningTimeMs: Long,
        out: ArrayList<Renderer>,
    ) {
        val builder = MediaCodecVideoRenderer.Builder(context)
            .setMediaCodecSelector(mediaCodecSelector)
            .setCodecAdapterFactory(getCodecAdapterFactory())
            .setAllowedJoiningTimeMs(allowedVideoJoiningTimeMs)
            .setEnableDecoderFallback(enableDecoderFallback)
            .setEventHandler(eventHandler)
            .setEventListener(eventListener)
            .setMaxDroppedFramesToNotify(MAX_DROPPED_VIDEO_FRAME_COUNT_TO_NOTIFY)
        val isNeverChanged = PictureTrial.surfaceTime == PictureTrial.SurfaceTime.NEVER_CHANGED
        out += object : MediaCodecVideoRenderer(builder) {
            override fun codecNeedsSetOutputSurfaceWorkaround(name: String) =
                isNeverChanged || super.codecNeedsSetOutputSurfaceWorkaround(name)
        }
    }
}
