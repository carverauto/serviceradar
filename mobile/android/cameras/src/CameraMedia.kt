package com.serviceradar.mobile.cameras

import java.time.Duration
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** What the phone is connected to. Another [id] is another network. */
data class Network(val id: String, val isMetered: Boolean)

/** The size of a picture on the screen, in pixels. The server chooses the stream that fits. */
data class Tile(val width: Int, val height: Int) {
    /** The same shape, no larger than [most]. */
    internal fun fitted(most: Tile): Tile = when {
        width <= most.width && height <= most.height -> this

        width.toLong() * most.height >= height.toLong() * most.width ->
            Tile(most.width, maxOf(1, (height.toLong() * most.width / width).toInt()))

        else -> Tile(maxOf(1, (width.toLong() * most.height / height).toInt()), most.height)
    }
}

/** Helps the phone and the installation to reach each other. It has no `toString`: it holds a password. */
class IceServer(val urls: List<String>, val username: String?, val credential: String?)

/** A network address of one side, in the fields of the server's signalling. */
data class IceCandidate(val candidate: String, val sdpMid: String?, val sdpMLineIndex: Int?)

/** What the app does with the video libraries of the phone. All calls and events use the thread of the app model. */
interface CameraMedia {
    val network: StateFlow<Network>

    /** @throws MediaException when this phone cannot show live video. */
    fun live(iceServers: List<IceServer>, onEvent: (LiveEvent) -> Unit): LiveViewer

    /** @throws MediaException when this phone cannot play recordings. */
    fun recording(onEvent: (RecordingEvent) -> Unit): RecordingPlayer
}

class MediaException(message: String) : Exception(message)

sealed interface LiveEvent {
    /** An address of this phone, for the server. */
    data class LocalCandidate(val candidate: IceCandidate) : LiveEvent

    /** The first picture arrived and could be decoded. */
    data object FirstFrame : LiveEvent

    /** The connection is over. An interruption that can end by itself is not reported. */
    data object Failed : LiveEvent
}

/** Receives the live video of one camera. No event follows [close]. */
interface LiveViewer {
    /**
     * Returns the answer to the [offer] of the server.
     *
     * @throws MediaException when the offer cannot be answered.
     */
    suspend fun answer(offer: String): String

    /** Also before the offer. Those it already had are ignored. */
    fun addRemoteCandidates(candidates: List<IceCandidate>)

    fun close()
}

enum class RecordingState {
    /** Waits for video. It goes on by itself. */
    LOADING,
    PLAYING,
    PAUSED,

    /** At the end, and no next playlist was there in time. */
    ENDED,
}

sealed interface RecordingEvent {
    data class State(val state: RecordingState) : RecordingEvent

    /** The prepared playlist is now the current one, and positions count from its start. */
    data object NextStarted : RecordingEvent

    /** Playing stopped. [isRefused] when the installation does not accept the ticket in the address any more. */
    data class Failed(val isRefused: Boolean) : RecordingEvent
}

/** Plays recordings from playlists, one after the other. No event follows [close]. */
interface RecordingPlayer {
    /** The time since the start of the current playlist. */
    val position: Duration

    /** Loads a playlist in place of everything before and goes to [at]. It plays when [play] was called last. */
    fun open(playlist: String, at: Duration)

    /** Plays this one right after the current one. After [RecordingState.ENDED] it comes too late. */
    fun prepareNext(playlist: String)

    fun play()

    fun pause()

    /** Goes to a time in the current playlist. */
    fun seek(to: Duration)

    fun close()
}

/** For an app without the video libraries. It shows stills and lists, and no video. */
object NoCameraMedia : CameraMedia {
    override val network: StateFlow<Network> = MutableStateFlow(Network("", isMetered = false))

    override fun live(iceServers: List<IceServer>, onEvent: (LiveEvent) -> Unit) = throw MediaException(MISSING)

    override fun recording(onEvent: (RecordingEvent) -> Unit) = throw MediaException(MISSING)

    private const val MISSING = "this app has no video libraries"
}
