package com.serviceradar.mobile.video

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.keepScreenOn
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.cameras.LiveCamera
import com.serviceradar.mobile.cameras.LiveState
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.cameras.Tile
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.media.LiveVideoView
import com.serviceradar.mobile.observe.BrowserButton
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.panels.RowItem
import com.serviceradar.mobile.panels.StatusMark
import com.serviceradar.mobile.platform.LocalPictureInPicture
import com.serviceradar.mobile.platform.PhoneLiveViewer
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.RetryButton

/** The picture of a camera, live or recorded, with the little there is to do below it. */
@Composable
fun CameraContent(screen: CameraScreen, place: Place, modifier: Modifier = Modifier) {
    val part by screen.part.collectAsState()
    val stills by screen.stills.collectAsState()
    val still = stills[screen.camera.id]
    val isSmall = LocalPictureInPicture.current.isActive
    BoxWithConstraints(modifier.fillMaxSize()) {
        val picture = Modifier.fillMaxWidth().height(minOf(maxWidth / PICTURE_SHAPE, maxHeight))
        Column(Modifier.verticalScroll(rememberScrollState())) {
            when (part) {
                CameraScreen.Part.LIVE -> screen.live?.let { live ->
                    LivePicture(live, screen.title, still, picture)
                    if (!isSmall) {
                        PartChoice(screen)
                        LiveNotes(live, still)
                    }
                }

                CameraScreen.Part.RECORDINGS -> screen.recordings?.let { recordings ->
                    RecordingsPart(recordings, screen.title, place, picture) { PartChoice(screen) }
                }

                null -> StillPicture(still, description = null, picture)
            }
            if (!isSmall) {
                RowItem(screen.camera.row, onDetails = null, inset = Spacing.medium)
                BrowserButton(WebPath.of("/cameras", screen.camera.id), place)
            }
        }
    }
}

/** Nothing to choose from when the user may see only one part. */
@Composable
private fun PartChoice(screen: CameraScreen) {
    val chosen by screen.part.collectAsState()
    if (screen.parts.size < 2) return
    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(Spacing.medium)) {
        screen.parts.forEachIndexed { index, part ->
            SegmentedButton(
                selected = part == chosen,
                onClick = { screen.show(part) },
                shape = SegmentedButtonDefaults.itemShape(index, screen.parts.size),
            ) { Text(part.title) }
        }
    }
}

/** The still covers the video until its first picture is here. */
@Composable
private fun LivePicture(live: LiveCamera, name: String, still: Still?, modifier: Modifier) {
    val state by live.state.collectAsState()
    val viewer by live.viewer.collectAsState()
    val isLive = state == LiveState.Live
    val pictureInPicture = LocalPictureInPicture.current
    DisposableEffect(isLive) {
        pictureInPicture.offer(isLive)
        onDispose { pictureInPicture.offer(false) }
    }
    Box(modifier.onSizeChanged { live.tile = Tile(maxOf(1, it.width), maxOf(1, it.height)) }) {
        (viewer as? PhoneLiveViewer)?.let {
            val label = stringResource(R.string.live_picture_of, name)
            val spoken = if (isLive) Modifier.keepScreenOn().semantics { contentDescription = label } else Modifier
            LiveVideoView(it.video, spoken.fillMaxSize())
        }
        if (!isLive) StillPicture(still, stringResource(R.string.picture_of, name))
        // It is an answer to nothing that the user does, so a screen reader has to say it.
        val spoken = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
        StateMark(state, spoken.align(Alignment.BottomStart).padding(Spacing.small))
    }
}

@Composable
private fun StateMark(state: LiveState, modifier: Modifier) = when (state) {
    LiveState.Live -> StatusMark(Status.OK, state.word, modifier)

    is LiveState.Ended -> StatusMark(Status.WARNING, state.word, modifier)

    LiveState.Connecting, LiveState.Reconnecting -> WaitingMark(state.word, modifier)

    // A sentence says it.
    LiveState.Off -> Unit
}

@Composable
private fun WaitingMark(word: String, modifier: Modifier) {
    val colors = LocalPalette.current.status(Status.UNKNOWN)
    Row(
        modifier
            .background(colors.background, RoundedCornerShape(Radius.small))
            .padding(horizontal = Spacing.small, vertical = Spacing.xsmall),
        horizontalArrangement = Arrangement.spacedBy(Spacing.xsmall),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        CircularProgressIndicator(
            Modifier.size(16.dp).clearAndSetSemantics {},
            color = colors.foreground,
            strokeWidth = 2.dp,
        )
        Text(word, color = colors.foreground, style = MaterialTheme.typography.labelMedium)
    }
}

/** When the still was taken, and why there is no live picture. */
@Composable
private fun LiveNotes(live: LiveCamera, still: Still?) {
    val state by live.state.collectAsState()
    if (state != LiveState.Live) {
        captionOf(still)?.let { StillCaption(it, Modifier.padding(horizontal = Spacing.medium)) }
    }
    state.text?.let { text ->
        Text(
            text,
            Modifier
                .padding(horizontal = Spacing.medium, vertical = Spacing.small)
                .semantics { liveRegion = LiveRegionMode.Polite },
        )
    }
    if (state is LiveState.Ended) RetryButton(live::retry)
}
