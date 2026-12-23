package com.serviceradar.mobile.media

import android.view.SurfaceView
import android.view.TextureView
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import org.webrtc.RendererCommon
import org.webrtc.SurfaceViewRenderer

/** Shows the whole picture of [viewer] in the middle of its space. */
@Composable
fun LiveVideoView(viewer: LiveViewer, modifier: Modifier = Modifier) = key(viewer) {
    var aspectRatio by remember { mutableFloatStateOf(0f) }
    Fitted(aspectRatio, modifier) { fitted ->
        AndroidView(
            factory = { context ->
                SurfaceViewRenderer(context).apply {
                    init(LiveEngine.egl.eglBaseContext, PictureSize { ratio -> post { aspectRatio = ratio } })
                    viewer.show(this)
                }
            },
            modifier = fitted,
            onRelease = { view ->
                viewer.hide(view)
                view.release()
            },
        )
    }
}

/** Shows the whole picture of [player] in the middle of its space. */
@Composable
fun RecordingVideoView(player: RecordingPlayer, modifier: Modifier = Modifier) = key(player) {
    Fitted(player.aspectRatio, modifier) { fitted ->
        AndroidView(
            factory = { context ->
                (if (PictureTrial.isTexture) TextureView(context) else SurfaceView(context)).also(player::show)
            },
            modifier = fitted,
            onRelease = player::hide,
        )
    }
}

/** The view must get the shape of the picture, because a picture always fills its view. 0 means not known yet. */
@Composable
private fun Fitted(aspectRatio: Float, modifier: Modifier, video: @Composable (Modifier) -> Unit) {
    Box(modifier, contentAlignment = Alignment.Center) {
        video(if (aspectRatio > 0f) Modifier.aspectRatio(aspectRatio) else Modifier)
    }
}

private class PictureSize(private val onChange: (Float) -> Unit) : RendererCommon.RendererEvents {
    override fun onFirstFrameRendered() = Unit

    override fun onFrameResolutionChanged(width: Int, height: Int, rotation: Int) {
        if (width > 0 && height > 0) {
            onChange(if (rotation % 180 == 0) width.toFloat() / height else height.toFloat() / width)
        }
    }
}
