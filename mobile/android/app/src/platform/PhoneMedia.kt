package com.serviceradar.mobile.platform

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import com.serviceradar.mobile.cameras.CameraMedia
import com.serviceradar.mobile.cameras.IceCandidate
import com.serviceradar.mobile.cameras.IceServer
import com.serviceradar.mobile.cameras.LiveEvent
import com.serviceradar.mobile.cameras.LiveViewer
import com.serviceradar.mobile.cameras.MediaException
import com.serviceradar.mobile.cameras.Network
import com.serviceradar.mobile.cameras.RecordingEvent
import com.serviceradar.mobile.cameras.RecordingPlayer
import com.serviceradar.mobile.cameras.RecordingState
import com.serviceradar.mobile.media.IceCandidate as VideoCandidate
import com.serviceradar.mobile.media.IceServer as VideoServer
import com.serviceradar.mobile.media.LiveEvent as VideoEvent
import com.serviceradar.mobile.media.LiveState as VideoState
import com.serviceradar.mobile.media.LiveViewer as LiveVideo
import com.serviceradar.mobile.media.LiveViewerException
import com.serviceradar.mobile.media.RecordingEvent as PlayerEvent
import com.serviceradar.mobile.media.RecordingFailure
import com.serviceradar.mobile.media.RecordingPlayer as RecordedVideo
import com.serviceradar.mobile.media.RecordingState as PlayerState
import java.time.Duration
import kotlin.time.toJavaDuration
import kotlin.time.toKotlinDuration
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** The network and the video libraries of the phone, for as long as the app runs. */
class PhoneMedia(private val context: Context) : CameraMedia {
    private val current = MutableStateFlow(Network("", isMetered = false))

    override val network: StateFlow<Network> = current.asStateFlow()

    init {
        // A network that is lost is no news before there is another one: only then can a camera connect again.
        val callback =
            object : ConnectivityManager.NetworkCallback() {
                override fun onCapabilitiesChanged(network: android.net.Network, capabilities: NetworkCapabilities) {
                    val isFree = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                    current.value = Network("$network", isMetered = !isFree)
                }
            }
        context.getSystemService(ConnectivityManager::class.java)
            .registerDefaultNetworkCallback(callback, Handler(Looper.getMainLooper()))
    }

    override fun live(iceServers: List<IceServer>, onEvent: (LiveEvent) -> Unit): LiveViewer {
        val servers = iceServers.map { VideoServer(it.urls, it.username, it.credential) }
        return PhoneLiveViewer(LiveVideo(context, servers) { event -> event.forModel()?.let(onEvent) })
    }

    override fun recording(onEvent: (RecordingEvent) -> Unit): RecordingPlayer =
        PhoneRecordingPlayer(RecordedVideo(context) { onEvent(it.forModel()) })
}

/** A view shows its [video]. */
class PhoneLiveViewer(val video: LiveVideo) : LiveViewer {
    override suspend fun answer(offer: String): String = try {
        video.answer(offer)
    } catch (e: LiveViewerException) {
        throw MediaException(e.message.orEmpty())
    }

    override fun addRemoteCandidates(candidates: List<IceCandidate>) =
        video.addRemoteCandidates(candidates.map { VideoCandidate(it.candidate, it.sdpMid, it.sdpMLineIndex) })

    override fun close() = video.close()
}

/** A view shows its [video]. */
class PhoneRecordingPlayer(val video: RecordedVideo) : RecordingPlayer {
    override val position: Duration
        get() = video.position.toJavaDuration()

    override fun open(playlist: String, at: Duration) = video.open(playlist, at.toKotlinDuration())

    override fun prepareNext(playlist: String) = video.prepareNext(playlist)

    override fun play() = video.play()

    override fun pause() = video.pause()

    override fun seek(to: Duration) = video.seek(to.toKotlinDuration())

    override fun close() = video.close()
}

/** Null for what can still end well. */
private fun VideoEvent.forModel(): LiveEvent? = when (this) {
    is VideoEvent.LocalCandidate ->
        LiveEvent.LocalCandidate(IceCandidate(candidate.candidate, candidate.sdpMid, candidate.sdpMLineIndex))

    VideoEvent.FirstFrame -> LiveEvent.FirstFrame

    is VideoEvent.State -> LiveEvent.Failed.takeIf { state == VideoState.FAILED }
}

private fun PlayerEvent.forModel(): RecordingEvent = when (this) {
    is PlayerEvent.State -> RecordingEvent.State(
        when (state) {
            PlayerState.LOADING -> RecordingState.LOADING
            PlayerState.PLAYING -> RecordingState.PLAYING
            PlayerState.PAUSED -> RecordingState.PAUSED
            PlayerState.ENDED -> RecordingState.ENDED
        },
    )

    PlayerEvent.NextStarted -> RecordingEvent.NextStarted

    is PlayerEvent.Failed -> RecordingEvent.Failed(isRefused = reason == RecordingFailure.REFUSED)
}
