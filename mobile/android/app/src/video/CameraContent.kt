package com.serviceradar.mobile.video

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.keepScreenOn
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleStartEffect
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.cameras.LiveCamera
import com.serviceradar.mobile.cameras.LiveState
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.cameras.Thumbnail
import com.serviceradar.mobile.cameras.Tile
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.media.LiveVideoView
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.platform.LocalPictureInPicture
import com.serviceradar.mobile.platform.PhoneLiveViewer
import com.serviceradar.mobile.ui.BackButton
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.NameText
import com.serviceradar.mobile.ui.R as UiR
import com.serviceradar.mobile.ui.isLargeText
import java.time.Instant

/** Below this height a page has no room for a picture that stays. */
private val LOW = 480.dp

/** How much of the height a picture that stays may take. The day below it needs room too. */
private const val MOST_HEIGHT = 0.55f

/** The picture of a camera, live or recorded, and the day of its recordings below it. */
@Composable
fun CameraContent(screen: CameraScreen, place: Place, frame: Frame, modifier: Modifier = Modifier) {
    val part by screen.part.collectAsState()
    val recordings = screen.recordings
    // A live picture over another app is all there is room for.
    if (LocalPictureInPicture.current.isActive) {
        return Picture(screen, part, finger = null, frame.now, modifier.fillMaxSize())
    }
    val day = recordings?.day?.collectAsState()?.value
    // Where a finger is on the timeline.
    val finger = remember(day) { mutableStateOf<Instant?>(null) }
    val list = rememberLazyListState()
    val timeline = recordings?.let {
        rememberTimeline(it, isShown = part == CameraScreen.Part.RECORDINGS, finger, frame.now)
    }
    // Repeated when the user is back, because the day can be another one then.
    if (recordings != null) {
        LifecycleStartEffect(screen) {
            screen.showDay()
            onStopOrDispose {}
        }
    }
    val hasBar = part == CameraScreen.Part.RECORDINGS && timeline != null
    val below = if (hasBar) 0.dp else WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
    Column(modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.weight(1f)) {
            val scrolls = isLargeText() || maxHeight < LOW
            val most = if (scrolls) maxHeight else maxHeight * MOST_HEIGHT
            val size = Modifier.fillMaxWidth().height(minOf(maxWidth / PICTURE_SHAPE, most))
            val top: @Composable () -> Unit = {
                CameraTop(screen, place, frame.onBack)
                Picture(screen, part, finger.value, frame.now, size)
                when (part) {
                    CameraScreen.Part.LIVE -> screen.live?.let { LiveLine(it, screen, frame.now) }

                    CameraScreen.Part.RECORDINGS -> recordings?.let {
                        val showLive = { screen.show(CameraScreen.Part.LIVE) }
                        RecordingLine(it, finger.value, onLive = if (screen.live == null) null else showLive)
                    }

                    null -> Unit
                }
            }
            Column {
                if (!scrolls) top()
                LazyColumn(Modifier.fillMaxSize(), list, PaddingValues(bottom = Spacing.large + below)) {
                    if (scrolls) item(key = "top") { Column { top() } }
                    if (recordings != null) recordingsDay(recordings, timeline, place, screen)
                }
            }
            // Where everything scrolls, a jump to an hour would take the picture away.
            timeline?.let { FollowDay(it, list, recordings, isStill = scrolls) }
        }
        if (hasBar) RecordingBar(recordings)
    }
}

/** The name of the camera, and the way to its page in the browser. */
@Composable
private fun CameraTop(screen: CameraScreen, place: Place, onBack: (() -> Unit)?) = Row(
    Modifier.fillMaxWidth().statusBarsPadding().heightIn(min = 64.dp)
        .padding(
            start = LocalPageSide.current - if (onBack == null) 0.dp else 12.dp,
            end = LocalPageSide.current - 12.dp,
        ),
    verticalAlignment = Alignment.CenterVertically,
) {
    val palette = LocalPalette.current
    val titleStyle = if (onBack == null) TypeScale.title else TypeScale.heading
    onBack?.let { BackButton(it) }
    Column(Modifier.weight(1f).padding(vertical = Spacing.xsmall).semantics(mergeDescendants = true) { heading() }) {
        NameText(
            screen.title,
            style = titleStyle,
            color = palette.ink,
            maxLines = 2,
        )
        screen.camera.row.detail?.let { NameText(it, style = TypeScale.detail, color = palette.muted, maxLines = 1) }
    }
    val page = WebPath.of("/cameras", screen.camera.id) ?: return@Row
    var isOpen by remember { mutableStateOf(false) }
    Box {
        IconButton({ isOpen = true }) { Icon(painterResource(UiR.drawable.ic_more), stringResource(R.string.more)) }
        DropdownMenu(isOpen, { isOpen = false }) {
            DropdownMenuItem(
                { Text(stringResource(R.string.open_in_browser)) },
                {
                    isOpen = false
                    place.openPage(page)
                },
            )
        }
    }
}

@Composable
private fun Picture(
    screen: CameraScreen,
    part: CameraScreen.Part?,
    finger: Instant?,
    now: Instant,
    modifier: Modifier,
) {
    val stills by screen.stills.collectAsState()
    val still = stills[screen.camera.id]
    val recordings = screen.recordings
    Box(modifier.background(LocalPalette.current.subtle)) {
        when (part) {
            CameraScreen.Part.LIVE -> screen.live?.let { LivePicture(it, screen.title, still, Modifier.fillMaxSize()) }

            CameraScreen.Part.RECORDINGS ->
                recordings?.let {
                    RecordingPicture(it, screen.title, isScrubbing = finger != null, Modifier.fillMaxSize())
                }

            null -> StillPicture(still, description = null)
        }
        // A finger on the timeline already looks at a recording.
        if (part == CameraScreen.Part.LIVE && finger != null && recordings != null) {
            (recordings.thumbnail.collectAsState().value as? Thumbnail.Picture)?.let { Cover { Jpeg(it.jpeg, null) } }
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
        if (!isLive) StillPicture(still?.above(state.text), stringResource(R.string.picture_of, name))
    }
}
