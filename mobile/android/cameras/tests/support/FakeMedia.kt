package com.serviceradar.mobile.cameras

import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch

/** Stands in for the video libraries. It opens no connection, and [scope] and [clock] have the time of the test. */
class FakeMedia(private val scope: CoroutineScope, private val clock: Clock) : CameraMedia {
    override val network = MutableStateFlow(Network("wifi", isMetered = false))

    /** Every viewer the app has made, the newest last. */
    val viewers = mutableListOf<FakeLiveViewer>()

    /** Every player the app has made, the newest last. */
    val players = mutableListOf<FakeRecordingPlayer>()

    /** How much video there is behind an address. */
    var length: (playlist: String) -> Duration = { Duration.ofMinutes(10) }

    /** The installation refuses each ticket. */
    var refusesTickets = false

    /** How many addresses a viewer finds. */
    var candidates = 1

    /** This phone cannot show video. */
    var isBroken = false

    override fun live(iceServers: List<IceServer>, onEvent: (LiveEvent) -> Unit): LiveViewer {
        if (isBroken) throw MediaException("no decoder")
        return FakeLiveViewer(candidates, onEvent).also(viewers::add)
    }

    override fun recording(onEvent: (RecordingEvent) -> Unit): RecordingPlayer =
        FakeRecordingPlayer(scope, clock, { if (refusesTickets) null else length(it) }, onEvent).also(players::add)

    /** The phone moves on to another network. */
    fun changeNetwork(isMetered: Boolean) {
        network.value = Network("${network.value.id}+", isMetered)
    }
}

class FakeLiveViewer(private val candidates: Int, private val onEvent: (LiveEvent) -> Unit) : LiveViewer {
    val remoteCandidates = mutableListOf<IceCandidate>()
    var closes = 0
        private set

    override suspend fun answer(offer: String): String {
        repeat(candidates) {
            val address = "candidate:${it + 1} 1 udp 2130706431 192.0.2.20 ${50_000 + it} typ host"
            report(LiveEvent.LocalCandidate(IceCandidate(address, "0", 0)))
        }
        return ANSWER
    }

    override fun addRemoteCandidates(candidates: List<IceCandidate>) {
        remoteCandidates += candidates - remoteCandidates.toSet()
    }

    override fun close() {
        closes++
    }

    fun report(event: LiveEvent) {
        if (closes == 0) onEvent(event)
    }

    private companion object {
        val ANSWER = listOf(
            "v=0",
            "o=- 2 2 IN IP4 127.0.0.1",
            "s=-",
            "t=0 0",
            "a=group:BUNDLE 0",
            "m=video 9 UDP/TLS/RTP/SAVPF 96",
            "c=IN IP4 0.0.0.0",
            "a=mid:0",
            "a=recvonly",
            "a=ice-ufrag:phon",
            "a=ice-pwd:phoneexampleexample00001",
            "a=fingerprint:sha-256 " + List(32) { "CD" }.joinToString(":"),
            "a=setup:active",
            "a=rtcp-mux",
            "a=rtpmap:96 H264/90000",
        ).joinToString("") { "$it\r\n" }
    }
}

/** Plays as the clock goes on. A playlist without a [length] is refused. */
class FakeRecordingPlayer(
    private val scope: CoroutineScope,
    private val clock: Clock,
    private val length: (String) -> Duration?,
    private val onEvent: (RecordingEvent) -> Unit,
) : RecordingPlayer {
    /** The playlists it was given, in order. */
    val opened = mutableListOf<String>()
    var isClosed = false
        private set
    private var current: String? = null
    private var next: String? = null
    private var isPlaying = false

    /** Where it was at [since]. */
    private var from = Duration.ZERO
    private var since: Instant? = null
    private var end: Job? = null

    override val position: Duration
        get() = from + (since?.let { Duration.between(it, clock.instant()) } ?: Duration.ZERO)

    override fun open(playlist: String, at: Duration) {
        opened += playlist
        next = null
        end?.cancel()
        report(RecordingState.LOADING)
        if (length(playlist) == null) {
            current = null
            end = scope.launch { fail(isRefused = true) }
        } else {
            current = playlist
            run(at)
        }
    }

    override fun prepareNext(playlist: String) {
        opened += playlist
        next = playlist
    }

    override fun play() {
        isPlaying = true
        run(position)
    }

    override fun pause() {
        isPlaying = false
        run(position)
    }

    override fun seek(to: Duration) = run(to)

    override fun close() {
        isClosed = true
        end?.cancel()
    }

    fun fail(isRefused: Boolean) {
        from = position
        since = null
        current = null
        end?.cancel()
        onEvent(RecordingEvent.Failed(isRefused))
    }

    private fun run(at: Duration) {
        from = at
        since = null
        val playlist = current ?: return
        end?.cancel()
        report(if (isPlaying) RecordingState.PLAYING else RecordingState.PAUSED)
        if (!isPlaying) return
        since = clock.instant()
        end = scope.launch {
            delay(maxOf(0, (lengthOf(playlist) - at).toMillis()))
            arrive(playlist)
        }
    }

    private fun arrive(playlist: String) {
        val following = next
        if (following == null) {
            from = lengthOf(playlist)
            since = null
            report(RecordingState.ENDED)
            return
        }
        current = following
        next = null
        from = Duration.ZERO
        since = clock.instant()
        end = null
        onEvent(RecordingEvent.NextStarted)
        run(Duration.ZERO)
    }

    private fun lengthOf(playlist: String) = checkNotNull(length(playlist))

    private fun report(state: RecordingState) {
        if (!isClosed) onEvent(RecordingEvent.State(state))
    }
}
