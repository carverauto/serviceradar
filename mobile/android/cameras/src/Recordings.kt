package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartState
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** What the player shows. In a gap, [next] is the next recorded time of the day. */
data class Playback(val state: State, val at: Instant, val next: Instant? = null, val isLoading: Boolean = false) {
    enum class State {
        PAUSED,
        PLAYING,

        /** Nothing was recorded at this time. */
        GAP,

        /** The user can try again. */
        FAILED,
    }
}

/**
 * The recordings of a camera, one day at a time. The player gets windows of the recording, each with a ticket that
 * runs out. The next window is ready before the end of the one that plays.
 *
 * Call it only from the thread that [scope] runs on.
 */
class Recordings(
    private val camera: String,
    private val api: CamerasApi,
    private val address: InstallationAddress,
    private val media: CameraMedia,
    private val scope: CoroutineScope,
    private val clock: Clock,
    day: Day,
) {
    /** A day on the clock of the phone. */
    data class Day(val date: LocalDate, val zone: ZoneId) {
        val start: Instant = date.atStartOfDay(zone).toInstant()
        val end: Instant = date.plusDays(1).atStartOfDay(zone).toInstant()

        /** A time on the clock. When the clocks go back an hour is there twice, and the one nearer to [near] counts. */
        fun at(hour: Int, minute: Int, near: Instant): Instant {
            val time = date.atTime(hour, minute)
            return listOf(time.atZone(zone).withEarlierOffsetAtOverlap(), time.atZone(zone).withLaterOffsetAtOverlap())
                .map { it.toInstant() }.minBy { Duration.between(it, near).abs() }
        }

        companion object {
            fun of(time: Instant, zone: ZoneId) = Day(time.atZone(zone).toLocalDate(), zone)
        }
    }

    /** A window the player has. It can start before the time that was asked for. */
    private class Loaded(val playlist: Playlist, val end: Instant, val profile: String?) {
        val start: Instant
            get() = playlist.from
    }

    private val chosen = MutableStateFlow(day)
    private val current = MutableStateFlow<Playback?>(null)
    private val screen = MutableStateFlow<RecordingPlayer?>(null)

    val day: StateFlow<Day> = chosen.asStateFlow()

    /** What was recorded on [day]. Empty when that is nothing. */
    val recorded = Part(scope, clock) {
        chosen.value.let { api.timeline(camera, it.start, it.end) }.takeIf { it.parts.isNotEmpty() }
    }

    /** Null until the user goes to a time. */
    val playback: StateFlow<Playback?> = current.asStateFlow()

    /** Has the picture. Null while nothing is open. */
    val player: StateFlow<RecordingPlayer?> = screen.asStateFlow()

    /** The small picture for the place of the finger. */
    val thumbnail: StateFlow<Thumbnail?>
        get() = thumbnails.state

    /** The small pictures for the places that [seeBlocks] names, by their blocks. */
    val pictures: StateFlow<Map<String, Thumbnail.Picture>>
        get() = thumbnails.pictures

    private val thumbnails = Thumbnails(camera, api, scope, clock)
    private var loaded: Loaded? = null
    private var request: Job? = null
    private var next: Loaded? = null
    private var nextRequest: Job? = null
    private var isPlaying = false

    /** Tickets in a row that the installation refused before the player had video. */
    private var refusals = 0

    private val timeline: RecordedDay?
        get() = (recorded.state.value as? PartState.Shown)?.value

    fun open(day: Day) {
        if (day == chosen.value) return
        leave()
        current.value = null
        thumbnails.see(emptyList())
        chosen.value = day
        recorded.restart()
    }

    /** Does nothing before the day is here. */
    fun jumpTo(time: Instant) {
        if (timeline == null) return
        refusals = 0
        val here = loaded?.takeIf { time >= it.start && time < it.end && current.value?.state in SHOWN }
        if (here == null) return load(time)
        // First, because the player can report at once.
        show(time)
        player().seek(Duration.between(here.start, time))
    }

    /** Goes to the start of the recorded part after this time, or of the last one that ended before it. */
    fun step(isForward: Boolean) {
        val at = current.value?.at ?: if (isForward) Instant.MIN else return
        val part = if (isForward) timeline?.next(at) else timeline?.previous(at)
        part?.let { jumpTo(it.from) }
    }

    /** Goes on [by] a little time, or back, and stays on the day. Does nothing without a time. */
    fun skip(by: Duration) {
        val at = current.value?.at ?: return
        val day = chosen.value
        jumpTo((at + by).coerceIn(day.start, day.end.minusMillis(1)))
    }

    /** From a gap it goes on with the next part. Without a time yet it starts with the first one. */
    fun play() {
        isPlaying = true
        val now = current.value
        when {
            now == null || now.state == Playback.State.GAP -> step(isForward = true)

            now.state == Playback.State.FAILED -> retry()

            loaded == null -> if (request?.isActive == true) show(now.at, isLoading = true) else load(now.at)

            else -> {
                show(now.at, now.isLoading)
                player().play()
            }
        }
    }

    fun pause() {
        isPlaying = false
        update()
        screen.value?.pause()
        current.value?.takeIf { it.state in SHOWN }?.let { show(it.at, it.isLoading) }
    }

    /** Tries again what failed: to play, or to load the day. */
    fun retry() {
        refusals = 0
        val now = current.value
        if (now?.state == Playback.State.FAILED) load(now.at) else recorded.refresh()
    }

    /** Called every second while the user sees the player. */
    fun update() {
        thumbnails.load()
        // The camera still records this day.
        if (clock.instant() in chosen.value.start..chosen.value.end) recorded.refreshIfDue()
        val now = current.value ?: return
        if (now.state == Playback.State.GAP) current.value = now.copy(next = timeline?.next(now.at)?.from)
        val window = loaded ?: return
        if (now.state !in SHOWN || now.isLoading) return
        show(position(window))
        if (isPlaying && Duration.between(checkNotNull(current.value).at, window.end) <= AHEAD) prepareNext(window)
    }

    /** The user no longer sees the player. It stays at its time, and [play] goes on from there. */
    fun leave() {
        pause()
        request?.cancel()
        forgetWindow()
        screen.value?.close()
        screen.value = null
        current.value = current.value?.copy(isLoading = false)
        thumbnails.pause()
    }

    /** The finger is at [time] on the timeline, or has left it. */
    fun scrub(time: Instant?) = thumbnails.show(time?.let { timeline?.blockAt(it) })

    /** The user sees the places of the pictures of these [blocks], and no others. */
    fun seeBlocks(blocks: List<String>) = thumbnails.see(blocks)

    private fun load(time: Instant) {
        val profile = loaded?.profile
        request?.cancel()
        forgetWindow()
        val window = timeline?.window(time, profile)
        screen.value?.pause()
        if (window == null) {
            current.value = Playback(Playback.State.GAP, time, timeline?.next(time)?.from)
            return
        }
        show(time, isLoading = true)
        request = scope.launch {
            val answer = attempt { api.playback(camera, window) }
            ensureActive()
            answer.fold({ start(Loaded(it, window.to, window.profile), time) }, { fail() })
        }
    }

    private fun start(window: Loaded, time: Instant) {
        loaded = window
        val player =
            try {
                player()
            } catch (_: MediaException) {
                return fail()
            }
        show(time, isLoading = true)
        player.open(window.playlist.path.on(address), maxOf(Duration.between(window.start, time), Duration.ZERO))
        if (isPlaying) player.play() else player.pause()
    }

    private fun prepareNext(window: Loaded) {
        if (nextRequest != null) return
        val after = timeline?.window(window.end, window.profile) ?: return
        nextRequest = scope.launch {
            val answer = attempt { api.playback(camera, after) }
            ensureActive()
            // After a failure the end of this window asks again.
            val ready = answer.getOrNull()?.let { Loaded(it, after.to, after.profile) } ?: return@launch
            next = ready
            player().prepareNext(ready.playlist.path.on(address))
        }
    }

    private fun handle(event: RecordingEvent) {
        val window = loaded ?: return
        when (event) {
            is RecordingEvent.State -> when (event.state) {
                RecordingState.LOADING -> show(checkNotNull(current.value).at, isLoading = true)

                RecordingState.PLAYING, RecordingState.PAUSED -> {
                    refusals = 0
                    show(position(window))
                }

                // The next window was not ready in time, or there is none.
                RecordingState.ENDED -> load(window.end)
            }

            RecordingEvent.NextStarted -> {
                loaded = next ?: return
                next = null
                nextRequest = null
                update()
            }

            is RecordingEvent.Failed ->
                // The ticket ran out. Nobody needs to know.
                if (event.isRefused && ++refusals <= MAX_REFUSALS) load(position(window)) else fail()
        }
    }

    private fun fail() {
        val at = current.value?.at ?: return
        forgetWindow()
        screen.value?.pause()
        current.value = Playback(Playback.State.FAILED, at)
    }

    private fun show(time: Instant, isLoading: Boolean = false) {
        val state = if (isPlaying) Playback.State.PLAYING else Playback.State.PAUSED
        current.value = Playback(state, time, isLoading = isLoading)
    }

    private fun position(window: Loaded): Instant =
        (window.start + player().position).coerceIn(window.start, window.end)

    private fun forgetWindow() {
        nextRequest?.cancel()
        nextRequest = null
        next = null
        loaded = null
    }

    private fun player(): RecordingPlayer = screen.value ?: media.recording(::handle).also { screen.value = it }

    private companion object {
        /** The next window is asked for so long before the end of this one. */
        val AHEAD: Duration = Duration.ofMinutes(1)
        const val MAX_REFUSALS = 1
        val SHOWN = setOf(Playback.State.PAUSED, Playback.State.PLAYING)
    }
}
