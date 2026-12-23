package com.serviceradar.mobile.video

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.keepScreenOn
import androidx.compose.ui.res.painterResource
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
import com.serviceradar.mobile.cameras.Playback
import com.serviceradar.mobile.cameras.RecordingText
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.cameras.Thumbnail
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.media.RecordingVideoView
import com.serviceradar.mobile.panels.ChipButton
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.platform.PhoneRecordingPlayer
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.RetryButton
import com.serviceradar.mobile.ui.RoundButton
import com.serviceradar.mobile.ui.isLargeText
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Duration
import java.time.Instant

/** The line below a live picture: whether it is live, how old the still is, and why there is no live picture. */
@Composable
internal fun LiveLine(live: LiveCamera, screen: CameraScreen, now: Instant) = Column(
    Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(top = 14.dp),
) {
    val palette = LocalPalette.current
    val state by live.state.collectAsState()
    val stills by screen.stills.collectAsState()
    val still = (stills[screen.camera.id] as? Still.Picture)?.takeIf { state != LiveState.Live }
    val status = screen.camera.row.status?.status ?: Status.UNKNOWN
    FlowRow(
        Modifier.padding(horizontal = LocalPageSide.current),
        Arrangement.spacedBy(12.dp),
        Arrangement.spacedBy(Spacing.xsmall),
        itemVerticalAlignment = Alignment.CenterVertically,
    ) {
        // It is an answer to nothing that the user does, so it is spoken.
        StateWord(state, Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite })
        if (status != Status.OK) CameraMark(screen.camera.source, status, now, TypeScale.label)
        still?.let {
            Text(stringResource(R.string.picture_from, it.age(now)), color = palette.muted, style = TypeScale.detail)
        }
    }
    state.text?.let {
        Text(
            it,
            Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.small)
                .semantics { liveRegion = LiveRegionMode.Polite },
            color = palette.ink,
            style = TypeScale.body,
        )
    }
    if (state.canRetry) RetryButton(live::retry)
}

@Composable
private fun StateWord(state: LiveState, modifier: Modifier) {
    // The sentence below says why there never was a live picture.
    if (state == LiveState.Off || state is LiveState.NotOpened) return
    val palette = LocalPalette.current
    Row(modifier, Arrangement.spacedBy(Spacing.small), Alignment.CenterVertically) {
        val sign = Modifier.size(18.dp)
        when (state) {
            LiveState.Live -> {
                val red = palette.status(Status.CRITICAL).fill
                Canvas(sign) {
                    drawCircle(red, size.minDimension * 0.3f)
                    drawCircle(red, size.minDimension * 0.44f, style = Stroke(1.6.dp.toPx()))
                }
            }

            is LiveState.Ended ->
                Icon(painterResource(R.drawable.ic_camera_off), contentDescription = null, sign, palette.ink)

            else -> CircularProgressIndicator(sign.clearAndSetSemantics {}, strokeWidth = 2.dp)
        }
        Text(state.word, color = palette.ink, style = TypeScale.label)
    }
}

/** The line below a recorded picture: when it is from, and the way back to the live one. */
@Composable
internal fun RecordingLine(recordings: Recordings, finger: Instant?, onLive: (() -> Unit)?) = Column(
    Modifier.fillMaxWidth().heightIn(min = 58.dp).padding(horizontal = LocalPageSide.current).padding(top = 10.dp),
    Arrangement.spacedBy(Spacing.small),
) {
    val palette = LocalPalette.current
    val day by recordings.day.collectAsState()
    val playback by recordings.playback.collectAsState()
    val time = finger ?: playback?.at
    val isGap = playback?.state == Playback.State.GAP && finger == null
    val name = dayName(day)
    val words = listOfNotNull(
        if (isGap) name.replaceFirstChar(Char::uppercaseChar) else stringResource(R.string.recorded_on, name),
        time?.let { rememberTimes(day.zone).second(it) },
    ).joinToString(", ")
    val line = @Composable { inner: Modifier ->
        Row(inner, Arrangement.spacedBy(Spacing.small), Alignment.CenterVertically) {
            Icon(painterResource(R.drawable.ic_history), null, Modifier.size(18.dp), palette.ink)
            Text(words, color = palette.ink, style = TypeScale.label)
        }
    }
    val back: @Composable (Modifier) -> Unit = { inner ->
        onLive?.let { PillButton(stringResource(R.string.back_to_live), it, inner, height = 44.dp) }
    }
    if (isLargeText()) {
        line(Modifier)
        back(Modifier.fillMaxWidth())
    } else {
        Row(
            horizontalArrangement = Arrangement.spacedBy(Spacing.small),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            line(Modifier.weight(1f))
            back(Modifier)
        }
    }
    if (playback?.state == Playback.State.FAILED) {
        Text(RecordingText.NOT_PLAYED, color = palette.muted, style = TypeScale.body)
        TextButton(recordings::retry, Modifier.offset(x = (-12).dp)) { Text(stringResource(R.string.try_again)) }
    }
    playback?.takeIf { it.state == Playback.State.GAP }?.next?.let { next ->
        ChipButton(stringResource(R.string.go_to, rememberFormats().time(next)), { recordings.jumpTo(next) })
    }
}

/** The picture of a recording, or what is in its place. */
@Composable
internal fun RecordingPicture(recordings: Recordings, name: String, isScrubbing: Boolean, modifier: Modifier) =
    Box(modifier, contentAlignment = Alignment.Center) {
        val player by recordings.player.collectAsState()
        val playback = recordings.playback.collectAsState().value
        val recorded by recordings.recorded.state.collectAsState()
        (player as? PhoneRecordingPlayer)?.let {
            val label = stringResource(R.string.recording_of, name)
            val isPlaying = playback?.state == Playback.State.PLAYING
            val awake = if (isPlaying) Modifier.keepScreenOn() else Modifier
            RecordingVideoView(it.video, awake.fillMaxSize().semantics { contentDescription = label })
        }
        // The player keeps its last picture, which would be of another time.
        when {
            isScrubbing -> {
                val thumbnail by recordings.thumbnail.collectAsState()
                Cover {
                    when (val under = thumbnail) {
                        is Thumbnail.Picture -> Jpeg(under.jpeg, description = null)
                        Thumbnail.Busy -> CoverText(RecordingText.THUMBNAIL_BUSY)
                        null -> Unit
                    }
                }
            }

            playback == null -> Cover {
                if (recorded is PartState.Shown) CoverText(stringResource(R.string.recording_hint))
            }

            playback.state == Playback.State.GAP -> Cover { CoverText(stringResource(R.string.recording_gap)) }

            playback.state == Playback.State.FAILED -> Cover {}

            playback.isLoading -> {
                val label = stringResource(R.string.loading)
                CircularProgressIndicator(Modifier.clearAndSetSemantics { contentDescription = label })
            }

            // After the background the player is gone until the user plays on.
            player == null -> Cover {}
        }
    }

/** The buttons to move in the recordings, below the page. */
@Composable
internal fun RecordingBar(recordings: Recordings) = SmallerText {
    val palette = LocalPalette.current
    val playback by recordings.playback.collectAsState()
    val isPlaying = playback?.state == Playback.State.PLAYING
    Column(Modifier.fillMaxWidth().background(palette.surface).pointerInput(Unit) {}.navigationBarsPadding()) {
        HorizontalDivider(color = palette.line)
        Row(
            Modifier.align(Alignment.CenterHorizontally).padding(horizontal = LocalPageSide.current, vertical = 10.dp)
                .widthIn(max = 380.dp).fillMaxWidth(),
            Arrangement.SpaceBetween,
            Alignment.CenterVertically,
        ) {
            val step = @Composable { icon: Int, label: Int, isEnabled: Boolean, onClick: () -> Unit ->
                RoundButton(icon, stringResource(label), onClick, size = 50.dp, isEnabled = isEnabled)
            }
            val hasTime = playback != null
            step(R.drawable.ic_previous_part, R.string.previous_recording, hasTime) {
                recordings.step(isForward = false)
            }
            step(R.drawable.ic_back_10, R.string.back_10, hasTime) { recordings.skip(SKIP.negated()) }
            Surface(
                if (isPlaying) recordings::pause else recordings::play,
                Modifier.size(92.dp, 56.dp),
                shape = CircleShape,
                color = palette.ink,
                contentColor = palette.canvas,
            ) {
                Box(contentAlignment = Alignment.Center) {
                    val (icon, label) =
                        if (isPlaying) R.drawable.ic_pause to R.string.pause else R.drawable.ic_play to R.string.play
                    Icon(painterResource(icon), stringResource(label), Modifier.size(28.dp))
                }
            }
            step(R.drawable.ic_forward_10, R.string.forward_10, hasTime) { recordings.skip(SKIP) }
            step(R.drawable.ic_next_part, R.string.next_recording, true) { recordings.step(isForward = true) }
        }
    }
}

private val SKIP: Duration = Duration.ofSeconds(10)
