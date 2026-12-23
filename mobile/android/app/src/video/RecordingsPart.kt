package com.serviceradar.mobile.video

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.keepScreenOn
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import com.serviceradar.mobile.R
import com.serviceradar.mobile.cameras.Playback
import com.serviceradar.mobile.cameras.RecordingText
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.cameras.Thumbnail
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.media.RecordingVideoView
import com.serviceradar.mobile.observe.PartContent
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.platform.PhoneRecordingPlayer
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** The recordings of one day. [picture] is the place of the picture, and [choice] comes below it. */
@Composable
internal fun RecordingsPart(
    recordings: Recordings,
    name: String,
    place: Place,
    picture: Modifier,
    choice: @Composable () -> Unit,
) {
    val day by recordings.day.collectAsState()
    val playback by recordings.playback.collectAsState()
    // Where the finger is on the timeline.
    var finger by remember(day) { mutableStateOf<Instant?>(null) }
    RecordingPicture(recordings, playback, name, isScrubbing = finger != null, picture)
    choice()
    DayChoice(day, recordings::open)
    PartContent(recordings.recorded, place.describe, RecordingText.NOTHING_RECORDED) { recorded ->
        Column(
            Modifier.padding(horizontal = LocalPageSide.current),
            verticalArrangement = Arrangement.spacedBy(Spacing.small),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            val at = finger ?: playback?.at
            // It has its place from the start. The buttons would move when the first time appears.
            Text(
                rememberTimes(day.zone).second(at ?: day.start),
                if (at == null) Modifier.alpha(0f).clearAndSetSemantics {} else Modifier,
                style = MaterialTheme.typography.titleLarge,
            )
            Timeline(
                day,
                recorded,
                at,
                onScrub = {
                    finger = it
                    recordings.scrub(it)
                },
                onJump = recordings::jumpTo,
            )
            PlayButtons(recordings, isPlaying = playback?.state == Playback.State.PLAYING)
            playback?.takeIf { it.state == Playback.State.GAP }?.next?.let { next ->
                val time = rememberFormats().time(next)
                TextButton({ recordings.jumpTo(next) }) { Text(stringResource(R.string.go_to, time)) }
            }
            TimeChoice(day, at ?: day.start, recordings::jumpTo)
        }
    }
    if (playback?.state == Playback.State.FAILED) Notice(RecordingText.NOT_PLAYED, recordings::retry)
}

@Composable
private fun RecordingPicture(
    recordings: Recordings,
    playback: Playback?,
    name: String,
    isScrubbing: Boolean,
    modifier: Modifier,
) = Box(modifier, contentAlignment = Alignment.Center) {
    val player by recordings.player.collectAsState()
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

        playback == null -> Cover { CoverText(stringResource(R.string.recording_hint)) }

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

@Composable
private fun PlayButtons(recordings: Recordings, isPlaying: Boolean) = Row(
    Modifier.fillMaxWidth(),
    Arrangement.spacedBy(Spacing.large, Alignment.CenterHorizontally),
    Alignment.CenterVertically,
) {
    IconButton({ recordings.step(isForward = false) }) {
        Icon(painterResource(R.drawable.ic_previous_part), stringResource(R.string.previous_recording))
    }
    FilledIconButton(if (isPlaying) recordings::pause else recordings::play) {
        if (isPlaying) {
            Icon(painterResource(R.drawable.ic_pause), stringResource(R.string.pause))
        } else {
            Icon(painterResource(R.drawable.ic_play), stringResource(R.string.play))
        }
    }
    IconButton({ recordings.step(isForward = true) }) {
        Icon(painterResource(R.drawable.ic_next_part), stringResource(R.string.next_recording))
    }
}
