package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.Job
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.channels.SendChannel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** What the user sees of live view. */
sealed interface LiveState {
    /** The still stays until the first picture. */
    data object Connecting : LiveState

    data object Live : LiveState

    data object Reconnecting : LiveState

    /** The [message] says why. The user can try again. */
    data class Ended(val message: String) : LiveState

    /** Turned off on this installation. */
    data object Off : LiveState

    val word: String
        get() = when (this) {
            Connecting -> "Connecting"
            Live -> "Live"
            Reconnecting -> "Reconnecting"
            is Ended -> "Ended"
            Off -> "Off"
        }

    /** What the user must know. */
    val text: String?
        get() = when (this) {
            is Ended -> message
            Off -> LiveText.OFF
            Connecting, Live, Reconnecting -> null
        }
}

/**
 * One camera, live. It opens again at most three times in a row when the network changes or the connection
 * fails, each time after a longer pause.
 */
class LiveCamera(
    private val camera: String,
    private val sessions: LiveSessions,
    private val media: CameraMedia,
    private val clock: Clock,
    isOff: Boolean = false,
) {
    private val current = MutableStateFlow(if (isOff) LiveState.Off else LiveState.Connecting)
    private val shown = MutableStateFlow<LiveViewer?>(null)
    private var work: Job? = null

    val state: StateFlow<LiveState> = current.asStateFlow()

    /** Has the picture. Null while there is no connection. */
    val viewer: StateFlow<LiveViewer?> = shown.asStateFlow()

    /** The size of the picture on this phone. */
    var tile = Tile(DEFAULT_WIDTH, DEFAULT_HEIGHT)

    /** The user sees the camera. What ended stays so until [retry]. */
    fun start() {
        if (work == null && current.value !is LiveState.Ended && current.value != LiveState.Off) open()
    }

    /** The user no longer sees it, so its sessions are closed. */
    fun stop() {
        work?.cancel()
        work = null
        if (current.value == LiveState.Live || current.value == LiveState.Reconnecting) {
            current.value = LiveState.Connecting
        }
    }

    fun retry() {
        if (current.value is LiveState.Ended) open()
    }

    private fun open() {
        current.value = LiveState.Connecting
        work = sessions.launch { keepWatching() }
    }

    private suspend fun keepWatching() {
        var pauses = PAUSES.iterator()
        var isReconnecting = false
        while (true) {
            val end = watchOnce()
            if (end.watched >= STEADY) pauses = PAUSES.iterator()
            isReconnecting = isReconnecting || end.isLost
            current.value = when {
                end.state != null -> end.state
                !isReconnecting -> LiveState.Ended(LiveText.NOT_OPENED)
                !pauses.hasNext() -> LiveState.Ended(LiveText.LOST)
                else -> LiveState.Reconnecting
            }
            if (current.value != LiveState.Reconnecting) return
            delay(pauses.next())
        }
    }

    private sealed interface Step {
        /** The camera sends, and the server has an offer. */
        data object Offered : Step

        data object FirstFrame : Step

        /** With a [state] when trying again changes nothing. */
        class Over(val state: LiveState? = null, val isLost: Boolean = false) : Step
    }

    /** How a try ended. It [isLost] when there was a connection, and not when a request failed. */
    private class End(val state: LiveState?, val isLost: Boolean, val watched: Duration)

    private suspend fun watchOnce(): End = coroutineScope {
        val steps = Channel<Step>(Channel.UNLIMITED)
        val network = launch {
            media.network.drop(1).collect { steps.trySend(Step.Over(isLost = true)) }
        }
        // Not a part of this scope, because the sessions may take long to close.
        val connection = sessions.launch { connect(steps) }
        try {
            follow(steps)
        } finally {
            network.cancel()
            connection.cancel()
        }
    }

    private suspend fun follow(steps: ReceiveChannel<Step>): End {
        var pictureAt: Instant? = null
        while (true) {
            val patience = if (pictureAt == null) PATIENCE_MILLIS else Long.MAX_VALUE
            val step = withTimeoutOrNull(patience) { steps.receive() }
            when (step) {
                null -> return End(LiveState.Ended(LiveText.NO_ANSWER), isLost = false, Duration.ZERO)

                Step.Offered -> Unit

                Step.FirstFrame -> {
                    pictureAt = clock.instant()
                    current.value = LiveState.Live
                }

                is Step.Over -> {
                    val watched = pictureAt?.let { Duration.between(it, clock.instant()) } ?: Duration.ZERO
                    return End(step.state, step.isLost, watched)
                }
            }
        }
    }

    private suspend fun connect(steps: SendChannel<Step>) = reporting(steps) {
        sessions.watch(camera, tileFor(media.network.value)) { session ->
            // Tells it before the session is closed, which can take a while.
            reporting(steps) { show(session, steps) }
        }
    }

    private suspend fun reporting(steps: SendChannel<Step>, block: suspend () -> Unit) {
        try {
            block()
        } catch (e: LiveOver) {
            steps.trySend(Step.Over(e.state))
        } catch (_: ApiException) {
            steps.trySend(Step.Over())
        } catch (_: MediaException) {
            steps.trySend(Step.Over())
        }
    }

    private suspend fun show(session: LiveSessions.LiveSession, steps: SendChannel<Step>) {
        session.awaitReady()
        val offer = session.offer()
        steps.trySend(Step.Offered)
        val found = Channel<IceCandidate>(Channel.UNLIMITED)
        var following: Job? = null
        val viewer = media.live(offer.iceServers) { event ->
            when (event) {
                is LiveEvent.LocalCandidate -> found.trySend(event.candidate)

                LiveEvent.FirstFrame -> {
                    following?.cancel()
                    steps.trySend(Step.FirstFrame)
                }

                LiveEvent.Failed -> steps.trySend(Step.Over(isLost = true))
            }
        }
        shown.value = viewer
        try {
            coroutineScope {
                // The addresses found so far may be enough.
                following = launch { attempt { session.followCandidates(offer, viewer::addRemoteCandidates) } }
                session.answer(viewer.answer(offer.sdp))
                launch { sendAll(found, session) }
                awaitCancellation()
            }
        } finally {
            if (shown.value === viewer) shown.value = null
            viewer.close()
        }
    }

    /** Those that are found while a request is on its way go with the next one. */
    private suspend fun sendAll(found: ReceiveChannel<IceCandidate>, session: LiveSessions.LiveSession) {
        while (true) {
            val batch = mutableListOf(found.receive())
            while (batch.size < MAX_CANDIDATES) batch += found.tryReceive().getOrNull() ?: break
            session.send(batch)
        }
    }

    /** A connection that costs money by the byte gets a small picture. */
    private fun tileFor(network: Network): Tile = if (network.isMetered) tile.fitted(METERED) else tile

    private companion object {
        const val DEFAULT_WIDTH = 1280
        const val DEFAULT_HEIGHT = 720
        const val PATIENCE_MILLIS = 30_000L

        /** The most that is asked for on a metered network. */
        val METERED = Tile(640, 360)

        /** The most that the server takes at once. */
        const val MAX_CANDIDATES = 32

        /** Milliseconds before each try to connect again. */
        val PAUSES = listOf(1_000L, 2_000L, 4_000L)

        /** After so much picture the tries count from the start. */
        val STEADY: Duration = Duration.ofSeconds(30)
    }
}
