package com.serviceradar.mobile.media

import android.content.Context
import android.view.View
import androidx.media3.exoplayer.DefaultRenderersFactory

/** Throwaway: what the next player is made of. */
object PictureTrial {
    @Volatile var isFixed = true

    /** The view comes to the player only a while after the decoder has started. */
    @Volatile var isLate = false

    @Volatile var shown: View? = null

    const val LATE_MS = 1500L

    internal fun renderers(context: Context): DefaultRenderersFactory =
        if (isFixed) RecordingRenderers(context) else DefaultRenderersFactory(context)
}
