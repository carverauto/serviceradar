package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlin.math.abs
import kotlin.random.Random
import kotlinx.coroutines.CompletableDeferred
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
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** What the user sees of live view. */
sealed interface LiveState {
    /** The still stays until the first picture. */
    data object Connecting : LiveState

    data object Live : LiveState

    /** The app gets the picture back. While it [isWaiting] for the next try, the user can start that at once. */
    data class Reconnecting(val isWaiting: Boolean) : LiveState

    /** There was a picture, and it stopped. The [message] says why. The user can try again. */
    data class Ended(val message: String) : LiveState

    /** There was no picture since the camera was opened. The [message] says why. The user can try again. */
    data class NotOpened(val message: String) : LiveState

    /** Turned off on this installation. */
    data object Off : LiveState

    val word: String
        get() = when (this) {
            Connecting -> "Connecting"
            Live -> "Live"
            is Reconnecting -> "Reconnecting"
            is Ended -> "Ended"
            is NotOpened -> "Not opened"
            Off -> "Off"
        }

    /** What the user must know. */
    val text: String?
        get() = when (this) {
            is Ended -> message
            is NotOpened -> message
            Off -> LiveText.OFF
            Connecting, Live, is Reconnecting -> null
        }

    /** Whether the user can try again now. */
    val canRetry: Boolean
        get() = isOver || (this is Reconnecting && isWaiting)

    /** Nothing happens until the user tries again. */
    val isOver: Boolean
        get() = this is Ended || this is NotOpened
}

/**
 * One camera, live. When the picture is lost, it opens the camera again and again until the user leaves, each time
 * after a longer pause. The pauses are a little different on each phone: after a restart of the server many phones
 * come back at once.
 */
class LiveCamera(
    private val camera: String,
    private val sessions: LiveSessions,
    private val media: CameraMedia,
    private val clock: Clock,
    private val random: Random,
    isOff: Boolean = false,
) {
    private val current = MutableStateFlow(if (isOff) LiveState.Off else LiveState.Connecting)
    private val shown = MutableStateFlow<LiveViewer?>(null)
    private var work: Job? = null

    /** Ends the pause before the next try. */
    private var hurry: CompletableDeferred<Unit>? = null

    val state: StateFlow<LiveState> = current.asStateFlow()

    /** Has the picture. Null while there is no connection. */
    val viewer: StateFlow<LiveViewer?> = shown.asStateFlow()

    /** The size of the picture on this phone. */
    var tile = Tile(DEFAULT_WIDTH, DEFAULT_HEIGHT)

    /** The user sees the camera. What is over stays so until [retry]. */
    fun start() {
        if (work == null && !current.value.isOver && current.value != LiveState.Off) open()
    }

    /** The user no longer sees it, so its sessions are closed. */
    fun stop() {
        work?.cancel()
        work = null
        if (current.value == LiveState.Live || current.value is LiveState.Reconnecting) {
            current.value = LiveState.Connecting
        }
    }

    /** Opens what is over, or does not wait any longer for the next try. */
    fun retry() {
        when (current.value) {
            is LiveState.Ended, is LiveState.NotOpened -> open()
            is LiveState.Reconnecting -> hurry?.complete(Unit)
            else -> Unit
        }
    }

    private fun open() {
        current.value = LiveState.Connecting
        work = sessions.launch { keepWatching() }
    }

    private suspend fun keepWatching() {
        var tries = 0
        var isReconnecting = false
        var hadPicture = false
        while (true) {
            val end = watchOnce()
            isReconnecting = isReconnecting || end.isLost
            hadPicture = hadPicture || end.watched != null
            if (end.isOver || !isReconnecting) {
                current.value = over(end.why, hadPicture)
                return
            }
            if ((end.watched ?: Duration.ZERO) >= STEADY || end.hasOtherNetwork) tries = 0
            val isHurried = pause(tries, end)
            tries = if (isHurried) 0 else tries + 1
            current.value = LiveState.Reconnecting(isWaiting = false)
        }
    }

    private fun over(why: String?, hadPicture: Boolean): LiveState = when {
        why == null -> LiveState.Off
        hadPicture -> LiveState.Ended(why)
        else -> LiveState.NotOpened(why)
    }

    /** Returns true when the user or another network ends the pause early. */
    private suspend fun pause(tries: Int, end: End): Boolean {
        val hurry = CompletableDeferred<Unit>().also { this.hurry = it }
        current.value = LiveState.Reconnecting(isWaiting = true)
        val part = SPREAD * (2 * random.nextDouble() - 1)
        val usual = PAUSES[minOf(tries, PAUSES.lastIndex)] * MILLIS * (1 + part)
        // What a busy server asked for only gets longer.
        val millis = maxOf(usual, end.asked.toMillis() * (1 + abs(part))).toLong()
        return withTimeoutOrNull(millis) {
            val change = launch {
                media.network.first { it != end.network }
                hurry.complete(Unit)
            }
            hurry.await()
            change.cancel()
        } != null
    }

    private sealed interface Step {
        /** The app has room for the camera and opens it. */
        data object Begun : Step

        /** The camera sends, and the server has an offer. */
        data object Offered : Step

        data object FirstFrame : Step

        data object OtherNetwork : Step

        data object ConnectionFailed : Step

        /** Trying again changes nothing. */
        class Over(val why: String?) : Step

        data object RequestFailed : Step
    }

    /**
     * How a try ended, on which [network]. It was [watched] for so long, or had no picture. It [isLost] when there was a
     * connection, and not when a request failed. It [isOver] when trying again changes nothing. [why] is for the user,
     * and null when the installation has turned live view off. A busy server [asked] for a pause.
     */
    private class End(
        val network: Network,
        val watched: Duration?,
        val isOver: Boolean = false,
        val isLost: Boolean = false,
        val hasOtherNetwork: Boolean = false,
        val why: String? = LiveText.NOT_OPENED,
        val asked: Duration = Duration.ZERO,
    )

    /** One try to get the picture. */
    private inner class Try {
        val steps = Channel<Step>(Channel.UNLIMITED)

        /** The server was busy, and wants no request before this time. */
        private var busyUntil = Instant.MIN

        /** How much of that is left. */
        val asked: Duration
            get() = clock.instant().let { Duration.between(it, maxOf(it, busyUntil)) }

        fun isBusyFor(seconds: Long) {
            busyUntil = clock.instant().plusSeconds(seconds)
        }

        /** The one it uses. Null while it waits for others that are being closed. */
        var network: Network? = null
    }

    private suspend fun watchOnce(): End = coroutineScope {
        val thisTry = Try()
        val changes = launch {
            media.network.collect {
                if (thisTry.network != null && thisTry.network != it) thisTry.steps.trySend(Step.OtherNetwork)
            }
        }
        // Not a part of this scope, because the sessions may take long to close.
        val connection = sessions.launch { connect(thisTry) }
        try {
            follow(thisTry)
        } finally {
            changes.cancel()
            connection.cancel()
        }
    }

    private suspend fun follow(thisTry: Try): End {
        var patience = Long.MAX_VALUE
        var pictureAt: Instant? = null
        while (true) {
            val step = withTimeoutOrNull(patience) { thisTry.steps.receive() }
            val network = thisTry.network ?: media.network.value
            val watched = pictureAt?.let { Duration.between(it, clock.instant()) }
            when (step) {
                null -> return End(network, watched, why = LiveText.NO_ANSWER, asked = thisTry.asked)

                Step.Begun, Step.Offered -> patience = PATIENCE_MILLIS

                Step.FirstFrame -> {
                    patience = Long.MAX_VALUE
                    pictureAt = clock.instant()
                    current.value = LiveState.Live
                }

                Step.OtherNetwork ->
                    return End(media.network.value, watched, isLost = true, hasOtherNetwork = true)

                Step.ConnectionFailed -> return End(network, watched, isLost = true, asked = thisTry.asked)

                is Step.Over -> return End(network, watched, isOver = true, why = step.why)

                Step.RequestFailed -> return End(network, watched, asked = thisTry.asked)
            }
        }
    }

    private suspend fun connect(thisTry: Try) = reporting(thisTry) {
        val begin = {
            val network = media.network.value
            thisTry.network = network
            thisTry.steps.trySend(Step.Begun)
            tileFor(network)
        }
        sessions.watch(camera, begin, thisTry::isBusyFor) { session ->
            // Tells it before the session is closed, which can take a while.
            reporting(thisTry) { show(session, thisTry.steps) }
        }
    }

    private suspend fun reporting(thisTry: Try, block: suspend () -> Unit) {
        try {
            block()
        } catch (e: LiveOver) {
            thisTry.steps.trySend(Step.Over(e.why))
        } catch (e: ApiException) {
            (e as? ApiException.ServerUnavailable)?.retryAfterSeconds?.let(thisTry::isBusyFor)
            thisTry.steps.trySend(Step.RequestFailed)
        } catch (_: MediaException) {
            thisTry.steps.trySend(Step.RequestFailed)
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

                LiveEvent.Failed -> steps.trySend(Step.ConnectionFailed)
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

        /** Seconds before each try to connect again. The last one stays. */
        val PAUSES = listOf(1, 2, 4, 8, 16, 30)
        const val MILLIS = 1_000L

        /** So much of a pause is random, up or down. */
        const val SPREAD = 0.3

        /** After so much picture the tries count from the start. */
        val STEADY: Duration = Duration.ofSeconds(30)
    }
}
