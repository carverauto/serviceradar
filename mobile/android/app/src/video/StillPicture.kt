package com.serviceradar.mobile.video

import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.LocalPalette
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** The usual shape of a camera picture. One of another shape is fitted into it. */
internal const val PICTURE_SHAPE = 16f / 9

/** The [still] of a camera, or why there is none. Null stands for one that is on its way. */
@Composable
internal fun StillPicture(
    still: Still?,
    description: String?,
    modifier: Modifier = Modifier,
    scale: ContentScale = ContentScale.Fit,
) = Cover(modifier) {
    when (still) {
        is Still.Picture -> Jpeg(still.jpeg, description, scale)

        is Still.Missing -> CoverText(still.message)

        null -> Icon(
            painterResource(R.drawable.ic_cameras),
            contentDescription = null,
            tint = LocalPalette.current.muted,
        )
    }
}

/** How old the [still] is. It has a ground of its own, because it stands on the picture. */
@Composable
internal fun StillAge(still: Still.Picture, now: Instant, modifier: Modifier = Modifier) {
    val palette = LocalPalette.current
    Text(
        still.age(now),
        modifier.background(palette.canvas.copy(alpha = 0.86f), RoundedCornerShape(Radius.small))
            .padding(horizontal = 7.dp, vertical = 3.dp),
        color = palette.ink,
        style = TypeScale.caption,
    )
}

/** Fills the place of a picture. */
@Composable
internal fun Cover(modifier: Modifier = Modifier, content: @Composable BoxScope.() -> Unit) = Box(
    modifier.fillMaxSize().background(LocalPalette.current.subtle),
    contentAlignment = Alignment.Center,
    content = content,
)

@Composable
internal fun CoverText(text: String) = Text(
    text,
    Modifier.padding(Spacing.small),
    color = LocalPalette.current.muted,
    style = MaterialTheme.typography.bodySmall,
    textAlign = TextAlign.Center,
)

@Composable
internal fun Jpeg(jpeg: ByteArray, description: String?, scale: ContentScale = ContentScale.Fit) =
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val width = constraints.maxWidth
        val picture by produceState<ImageBitmap?>(null, jpeg, width) {
            value = withContext(Dispatchers.Default) { decode(jpeg, width) }
        }
        picture?.let { Image(it, description, Modifier.fillMaxSize(), contentScale = scale) }
    }

/** Not much larger than [width], because a list holds many of them. Null when it is no picture. */
private fun decode(jpeg: ByteArray, width: Int): ImageBitmap? {
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, options)
    options.inSampleSize = maxOf(1, (options.outWidth / maxOf(1, width)).takeHighestOneBit())
    options.inJustDecodeBounds = false
    return BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, options)?.asImageBitmap()
}
