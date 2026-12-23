package com.serviceradar.mobile.media

import android.content.Context
import java.util.concurrent.Executors
import kotlinx.coroutines.asCoroutineDispatcher
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.EglBase
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory

/** What all viewers of the app share. */
internal object LiveEngine {
    /** All calls into WebRTC are made here, one after the other. Some, such as closing, can take long. */
    val dispatcher = Executors.newSingleThreadExecutor { Thread(it, "live-video") }.asCoroutineDispatcher()

    /** Decoders and views share it, so a decoded picture reaches the screen without a copy. */
    val egl: EglBase by lazy { EglBase.create() }

    private var factory: PeerConnectionFactory? = null

    fun run(work: () -> Unit) = dispatcher.executor.execute(work)

    /** Only for the thread of [dispatcher]. */
    fun factory(app: Context): PeerConnectionFactory = factory ?: create(app).also { factory = it }

    private fun create(app: Context): PeerConnectionFactory {
        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(app).createInitializationOptions(),
        )
        // Takes the decoder of the phone's hardware first.
        return PeerConnectionFactory.builder()
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(egl.eglBaseContext))
            .createPeerConnectionFactory()
    }
}

/** Passes on the two things that matter of what WebRTC reports, from a thread of its own. */
internal class ConnectionEvents(private val report: (LiveEvent) -> Unit) : PeerConnection.Observer {
    override fun onConnectionChange(state: PeerConnection.PeerConnectionState) {
        val next = when (state) {
            PeerConnection.PeerConnectionState.CONNECTING -> LiveState.CONNECTING
            PeerConnection.PeerConnectionState.CONNECTED -> LiveState.CONNECTED
            PeerConnection.PeerConnectionState.DISCONNECTED -> LiveState.INTERRUPTED
            PeerConnection.PeerConnectionState.FAILED -> LiveState.FAILED
            else -> return
        }
        report(LiveEvent.State(next))
    }

    override fun onIceCandidate(candidate: org.webrtc.IceCandidate) =
        report(LiveEvent.LocalCandidate(IceCandidate(candidate.sdp, candidate.sdpMid, candidate.sdpMLineIndex)))

    override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
    override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) = Unit
    override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
    override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) = Unit
    override fun onIceCandidatesRemoved(candidates: Array<org.webrtc.IceCandidate>) = Unit
    override fun onAddStream(stream: MediaStream) = Unit
    override fun onRemoveStream(stream: MediaStream) = Unit
    override fun onDataChannel(channel: DataChannel) = Unit
    override fun onRenegotiationNeeded() = Unit
}
