package com.serviceradar.mobile.video

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.CameraState
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.observe.icon
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.NameText
import com.serviceradar.mobile.ui.R as UiR
import com.serviceradar.mobile.ui.chosenGround
import com.serviceradar.mobile.ui.drawing.withWholeUnits
import com.serviceradar.mobile.ui.isLargeText
import java.time.Instant

/** How a camera stands in the list. */
internal enum class TileShape {
    /** The picture has the whole width. */
    LARGE,
    SMALL,

    /** A small picture beside the words, for a camera that is not online. */
    ROW,
}

/** A camera of the list: its still with the age of it, its name and, if it is not online, its state. */
@Composable
internal fun CameraTile(
    row: ExploreRow,
    still: Still?,
    shape: TileShape,
    isChosen: Boolean,
    now: Instant,
    modifier: Modifier,
    onOpen: () -> Unit,
) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val open = modifier.background(palette.canvas).then(chosenGround(isChosen)).clickable(onClick = onOpen)
        .semantics(mergeDescendants = true) {}
    if (shape == TileShape.ROW) {
        return Row(
            open.fillMaxWidth().padding(horizontal = side, vertical = 7.dp),
            Arrangement.spacedBy(14.dp),
            Alignment.CenterVertically,
        ) {
            SmallStill(still)
            TileWords(row, now, Modifier.weight(1f)) {
                val text = when (still) {
                    is Still.Picture -> stringResource(R.string.picture_from, still.age(now))

                    // When it was there last says more.
                    is Still.Missing -> still.message.takeIf { CameraState.lastActive(row.source, now) == null }

                    null -> null
                }
                text?.let { Text(it.withWholeUnits, color = palette.muted, style = TypeScale.caption) }
            }
            Icon(painterResource(R.drawable.ic_forward), contentDescription = null, tint = palette.muted)
        }
    }
    Column(open) {
        Box(Modifier.fillMaxWidth().aspectRatio(PICTURE_SHAPE)) {
            StillPicture(still, description = null, scale = ContentScale.Crop)
            (still as? Still.Picture)?.let {
                StillAge(it, now, Modifier.align(Alignment.BottomStart).padding(6.dp))
            }
        }
        val start = if (shape == TileShape.LARGE) side else minOf(side, Spacing.side)
        TileWords(row, now, Modifier.padding(start = start, end = Spacing.small, top = 9.dp, bottom = 14.dp)) {}
    }
}

@Composable
private fun SmallStill(still: Still?) = Box(Modifier.size(104.dp, 58.5.dp).clip(RoundedCornerShape(Radius.small))) {
    if (still is Still.Picture) {
        StillPicture(still, description = null, scale = ContentScale.Crop)
    } else {
        Cover {
            Icon(
                painterResource(R.drawable.ic_camera_off),
                contentDescription = null,
                tint = LocalPalette.current.muted,
            )
        }
    }
}

@Composable
private fun TileWords(row: ExploreRow, now: Instant, modifier: Modifier, more: @Composable () -> Unit) =
    Column(modifier, Arrangement.spacedBy(2.dp)) {
        NameText(row.row.title, style = TypeScale.heading, color = LocalPalette.current.ink)
        val status = row.row.status?.status ?: Status.UNKNOWN
        if (status != Status.OK) CameraMark(row.source, status, now)
        more()
    }

/** The state of a camera that is not online, and below it when it was there last. */
@Composable
internal fun CameraMark(camera: SrqlRow, status: Status, now: Instant, style: TextStyle = TypeScale.caption) = Column {
    val palette = LocalPalette.current
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        // The sign of a critical alert is only for alerts.
        val icon = if (status == Status.CRITICAL) UiR.drawable.ic_offline else status.icon
        val color = palette.status(status).foreground
        if (!isLargeText()) Icon(painterResource(icon), contentDescription = null, Modifier.size(16.dp), color)
        Text(CameraState.word(camera), color = color, fontWeight = FontWeight.SemiBold, style = style)
    }
    CameraState.lastActive(camera, now)?.let { Text(it.withWholeUnits, color = palette.muted, style = style) }
}
