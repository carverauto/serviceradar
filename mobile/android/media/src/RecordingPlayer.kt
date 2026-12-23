package com.serviceradar.mobile.media

import android.content.Context
import android.util.Log
import android.view.SurfaceView
import android.view.TextureView
import android.view.View
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.setValue
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.LoadErrorInfo
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds

/**
 * Plays recorded video from HLS playlists of the installation, one after the other, without sound.
 *
 * [RecordingVideoView] shows the video. Call everything on the main thread; [onEvent] is called there too, and not
 * after [close]. The app must have the permissions INTERNET and ACCESS_NETWORK_STATE.
 */
class RecordingPlayer(context: Context, private val onEvent: (RecordingEvent) -> Unit) {
    /** The one that was opened last. The threads that load read it. */
    @Volatile
    private var playlist = ""
    private val source = DataSource.Factory {
        InstallationDataSource(DefaultHttpDataSource.Factory().createDataSource()) { playlist }
    }
    private val player = ExoPlayer.Builder(
        context,
        TrialRenderers(context),
        HlsMediaSource.Factory(source).setLoadErrorHandlingPolicy(RetryUnlessRefused()),
    ).build()
    private var state: RecordingState? = null

    /** The shape of the picture, or 0 while it is not known. */
    internal var aspectRatio by mutableFloatStateOf(0f)
        private set

    /** The time since the start of the current playlist. */
    val position: Duration get() = player.currentPosition.milliseconds

    /** The length of the current playlist, or null while it is not known. */
    val duration: Duration? get() = player.duration.takeIf { it != C.TIME_UNSET }?.milliseconds

    init {
        player.trackSelectionParameters =
            player.trackSelectionParameters.buildUpon().setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, true).build()
        player.addListener(PlayerEvents())
    }

    /**
     * Loads a playlist in place of everything before and goes to [at]. It plays when [play] was called last, and
     * waits there when [pause] was. A new player waits.
     */
    fun open(playlist: String, at: Duration = Duration.ZERO) {
        state = null
        this.playlist = playlist
        Log.i("Probe", "open at=$at")
        player.setMediaItem(MediaItem.fromUri(playlist), at.inWholeMilliseconds)
        player.prepare()
    }

    /**
     * Plays this one, from the same installation, right after the current one. It takes the place of one that was
     * prepared before. After [RecordingState.ENDED] it comes too late: use [open].
     */
    fun prepareNext(playlist: String) {
        player.replaceMediaItems(1, player.mediaItemCount, listOf(MediaItem.fromUri(playlist)))
    }

    fun play() = player.play()

    fun pause() = player.pause()

    /** Goes to a time in the current playlist. */
    fun seek(to: Duration) = player.seekTo(to.inWholeMilliseconds)

    /** Ends playing and frees the decoder. A second call does nothing. */
    fun close() {
        if (!player.isReleased) player.release()
    }

    internal fun show(view: View) {
        PictureTrial.shown = view
        val isLate = PictureTrial.surfaceTime == PictureTrial.SurfaceTime.LATE
        view.postDelayed({ attach(view) }, if (isLate) PictureTrial.LATE_MS else 0)
    }

    private fun attach(view: View) {
        if (player.isReleased) return
        if (view is TextureView) player.setVideoTextureView(view) else player.setVideoSurfaceView(view as SurfaceView)
    }

    internal fun hide(view: View) =
        if (view is TextureView) player.clearVideoTextureView(view) else player.clearVideoSurfaceView(view as SurfaceView)

    private inner class PlayerEvents : Player.Listener {
        override fun onEvents(player: Player, events: Player.Events) {
            val next = when (player.playbackState) {
                Player.STATE_BUFFERING -> RecordingState.LOADING

                Player.STATE_READY -> if (player.playWhenReady) RecordingState.PLAYING else RecordingState.PAUSED

                Player.STATE_ENDED -> RecordingState.ENDED

                // Nothing is open, or playing failed.
                else -> return
            }
            Log.i("Probe", "state $next was $state play=${player.playWhenReady} at=${player.currentPosition}")
            if (next == state) return
            state = next
            onEvent(RecordingEvent.State(next))
        }

        override fun onMediaItemTransition(item: MediaItem?, reason: Int) {
            if (reason != Player.MEDIA_ITEM_TRANSITION_REASON_AUTO) return
            // The current playlist is always the first one.
            player.removeMediaItem(0)
            onEvent(RecordingEvent.NextStarted)
        }

        override fun onRenderedFirstFrame() {
            Log.i("Probe", "first frame at=${player.currentPosition}")
        }

        override fun onVideoSizeChanged(size: VideoSize) {
            if (size.width > 0 && size.height > 0) {
                aspectRatio = size.width * size.pixelWidthHeightRatio / size.height
            }
        }

        override fun onPlayerError(error: PlaybackException) = onEvent(RecordingEvent.Failed(reason(error)))
    }
}

private const val FORBIDDEN = 403
private const val FIRST_SERVER_ERROR = 500

private fun httpStatus(error: Throwable): Int? = generateSequence(error) { it.cause }
    .filterIsInstance<HttpDataSource.InvalidResponseCodeException>().firstOrNull()?.responseCode

private fun reason(error: PlaybackException): RecordingFailure {
    val status = httpStatus(error)
    return when {
        status == FORBIDDEN -> RecordingFailure.REFUSED
        status != null && status >= FIRST_SERVER_ERROR -> RecordingFailure.UNREACHABLE
        error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED -> RecordingFailure.UNREACHABLE
        error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT -> RecordingFailure.UNREACHABLE
        else -> RecordingFailure.UNPLAYABLE
    }
}

/** A refused ticket stays refused, so only other failures are tried again. */
private class RetryUnlessRefused : DefaultLoadErrorHandlingPolicy() {
    override fun getRetryDelayMsFor(failure: LoadErrorInfo): Long =
        if (httpStatus(failure.exception) == FORBIDDEN) C.TIME_UNSET else super.getRetryDelayMsFor(failure)
}
