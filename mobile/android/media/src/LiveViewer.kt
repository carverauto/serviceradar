package com.serviceradar.mobile.media

import android.content.Context
import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.webrtc.MediaConstraints
import org.webrtc.MediaStreamTrack
import org.webrtc.PeerConnection
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.VideoSink
import org.webrtc.VideoTrack

/**
 * Receives the live video of one camera. It sends nothing, and it never opens a camera, microphone or speaker.
 *
 * [LiveVideoView] shows the video. Call everything on the main thread; [onEvent] is called there too, and not after
 * [close]. The app must have the permissions INTERNET and ACCESS_NETWORK_STATE.
 */
class LiveViewer(context: Context, iceServers: List<IceServer>, private val onEvent: (LiveEvent) -> Unit) {
    private val main = Handler(Looper.getMainLooper())
    private var isClosed = false

    // These belong to the thread of LiveEngine.
    private var connection: PeerConnection? = null
    private var track: VideoTrack? = null
    private var isOfferApplied = false
    private val waiting = mutableListOf<IceCandidate>()
    private val known = mutableSetOf<String>()
    private val sinks = mutableSetOf<VideoSink>(FirstFrame { report(LiveEvent.FirstFrame) })

    init {
        val app = context.applicationContext
        LiveEngine.run {
            val configuration = PeerConnection.RTCConfiguration(iceServers.map { it.forWebRtc() })
            configuration.sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            connection = LiveEngine.factory(app).createPeerConnection(configuration, ConnectionEvents(::report))
        }
    }

    /**
     * Applies the server's offer and returns the answer to send back. Candidates of this phone arrive as events from
     * then on, possibly before this returns.
     */
    suspend fun answer(offer: String): String = withContext(LiveEngine.dispatcher) {
        applied { open().setRemoteDescription(it, SessionDescription(SessionDescription.Type.OFFER, offer)) }
        receiveOnlyVideo()
        isOfferApplied = true
        waiting.forEach(::use)
        waiting.clear()
        val answer = created { open().createAnswer(it, MediaConstraints()) }
        applied { open().setLocalDescription(it, answer) }
        answer.description
    }

    /** Takes the server's candidates, also before the offer. Those it already had are ignored. */
    fun addRemoteCandidates(candidates: List<IceCandidate>) = LiveEngine.run {
        for (candidate in candidates) {
            if (known.add(candidate.candidate)) if (isOfferApplied) use(candidate) else waiting += candidate
        }
    }

    /** Ends the connection. A second call does nothing. */
    fun close() {
        isClosed = true
        LiveEngine.run {
            track = null
            connection?.dispose()
            connection = null
        }
    }

    internal fun show(sink: VideoSink) = LiveEngine.run {
        sinks += sink
        track?.addSink(sink)
    }

    internal fun hide(sink: VideoSink) = LiveEngine.run {
        sinks -= sink
        track?.removeSink(sink)
    }

    private fun open(): PeerConnection = connection ?: throw LiveViewerException("no connection")

    private fun receiveOnlyVideo() {
        // Every read of this list ends the use of the objects from the read before.
        for (transceiver in open().transceivers) {
            if (transceiver.mediaType == MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO) {
                track = transceiver.receiver.track() as? VideoTrack
            } else {
                // Playing sound would open the speaker, and on some phones the microphone with it.
                transceiver.setDirection(RtpTransceiver.RtpTransceiverDirection.INACTIVE)
            }
        }
        sinks.forEach { track?.addSink(it) }
    }

    private fun use(candidate: IceCandidate) {
        connection?.addIceCandidate(
            org.webrtc.IceCandidate(candidate.sdpMid.orEmpty(), candidate.sdpMLineIndex ?: 0, candidate.candidate),
        )
    }

    private fun report(event: LiveEvent) {
        main.post { if (!isClosed) onEvent(event) }
    }
}

private fun IceServer.forWebRtc(): PeerConnection.IceServer = PeerConnection.IceServer.builder(urls)
    .setUsername(username.orEmpty())
    .setPassword(credential.orEmpty())
    .createIceServer()

private suspend fun applied(start: (SdpObserver) -> Unit) {
    suspendCancellableCoroutine { caller ->
        start(
            object : SdpObserver {
                override fun onSetSuccess() = caller.resume(Unit)
                override fun onSetFailure(error: String?) = caller.resumeWithException(refused(error))
                override fun onCreateSuccess(description: SessionDescription) = Unit
                override fun onCreateFailure(error: String?) = Unit
            },
        )
    }
}

private suspend fun created(start: (SdpObserver) -> Unit): SessionDescription = suspendCancellableCoroutine { caller ->
    start(
        object : SdpObserver {
            override fun onCreateSuccess(description: SessionDescription) = caller.resume(description)
            override fun onCreateFailure(error: String?) = caller.resumeWithException(refused(error))
            override fun onSetSuccess() = Unit
            override fun onSetFailure(error: String?) = Unit
        },
    )
}

private fun refused(error: String?) = LiveViewerException(error ?: "refused")

/** Calls [onArrival] once, for the first picture. */
private class FirstFrame(private val onArrival: () -> Unit) : VideoSink {
    private val hasArrived = AtomicBoolean()

    override fun onFrame(frame: org.webrtc.VideoFrame) {
        if (hasArrived.compareAndSet(false, true)) onArrival()
    }
}
