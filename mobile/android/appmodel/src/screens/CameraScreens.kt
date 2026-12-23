package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraAccess
import com.serviceradar.mobile.cameras.CameraMedia
import com.serviceradar.mobile.cameras.CameraQuery
import com.serviceradar.mobile.cameras.CamerasApi
import com.serviceradar.mobile.cameras.LiveCamera
import com.serviceradar.mobile.cameras.LiveSessions
import com.serviceradar.mobile.cameras.LiveState
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.cameras.Stills
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.Group
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.everySecond
import java.time.Clock
import java.time.ZoneId
import kotlin.random.Random
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** What the camera screens of one installation share. */
internal class Cameras(
    private val api: CamerasApi,
    private val address: InstallationAddress,
    private val media: CameraMedia,
    private val sessions: LiveSessions,
    scope: CoroutineScope,
    private val clock: Clock,
    private val random: Random,
) {
    val stills = Stills(api, scope, clock)

    /** Counts for the screens that open from now on. */
    var access = CameraAccess(live = null, hasRecordings = false)
        set(value) {
            field = value
            stills.isAllowed = value.live != null
        }

    fun live(camera: Camera): LiveCamera? = access.live?.let {
        LiveCamera(camera.id, sessions, media, clock, random, isOff = it == CameraAccess.Live.OFF)
    }

    fun recordings(camera: Camera, scope: CoroutineScope): Recordings? {
        if (!access.hasRecordings) return null
        val today = Recordings.Day.of(clock.instant(), ZoneId.systemDefault())
        return Recordings(camera.id, api, address, media, scope, clock, today)
    }
}

/** The cameras of the installation, with their stills. */
class CameraListScreen internal constructor(services: Services, private val scope: CoroutineScope) :
    Screen(Feature.CAMERA_LIST) {
    /** [typed] is in the search field, and [query] has it when the user stops typing for a moment. */
    data class State(val query: CameraQuery = CameraQuery(), val typed: String = "")

    private val current = MutableStateFlow(State())
    private val seen = MutableStateFlow(emptySet<String>())
    private val pictures = services.cameras.stills
    private var tiles = emptyList<String>()
    private var isVisible = false
    private var isOpen = false
    private var pause: Job? = null

    val state: StateFlow<State> = current.asStateFlow()
    val rows = RowList(services.srql, scope, services.clock)

    /** By the ID of the camera, which is the key of its row. */
    val stills: StateFlow<Map<String, Still>> = pictures.state

    /** Of all cameras the user has seen, so that a filter does not take the other choices away. */
    val vendors: StateFlow<Set<String>> = seen.asStateFlow()

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            scope.launch { rows.state.collect { state -> state.pages.forEach { remember(it.result.rows) } } }
            load()
        }
        isVisible = true
        try {
            everySecond {
                rows.refreshIfDue()
                pictures.see(this, tiles)
            }
        } finally {
            isVisible = false
            pictures.leave(this)
        }
    }

    /** The user sees the tiles of these [cameras], and no others. */
    fun see(cameras: List<String>) {
        tiles = cameras
        if (isVisible) pictures.see(this, cameras)
    }

    /** Called with every letter. */
    fun search(typed: String) {
        pause?.cancel()
        if (typed == current.value.typed) return
        current.value = current.value.copy(typed = typed)
        pause =
            scope.launch {
                delay(PAUSE_MILLIS)
                change { it }
            }
    }

    /** A null [choice] takes the choice of the [group] back. */
    fun choose(group: Group, choice: String?) = change { it.choosing(group, choice) }

    private fun change(edit: (CameraQuery) -> CameraQuery) {
        pause?.cancel()
        val (query, typed) = current.value
        val next = edit(query.searching(typed))
        current.value = State(next, typed)
        if (next.text != query.text) load()
    }

    private fun load() = rows.open(current.value.query.text, CameraQuery.PAGE_SIZE)

    private fun remember(rows: List<SrqlRow>) {
        seen.value += rows.mapNotNull { Camera.of(it)?.vendor }
    }

    override fun close() = scope.cancel()

    private companion object {
        const val PAUSE_MILLIS = 300L
    }
}

/** A camera with its live picture and its recordings. The user sees one of them at a time. */
class CameraScreen internal constructor(val camera: Camera, cameras: Cameras, private val scope: CoroutineScope) :
    Screen(Feature.CAMERA_LIVE) {
    enum class Part(val title: String) {
        LIVE("Live"),
        RECORDINGS("Recordings"),
    }

    val title = camera.name

    /** Null without the permission for it. */
    val live: LiveCamera? = cameras.live(camera)

    /** Null without the permission for them. */
    val recordings: Recordings? = cameras.recordings(camera, scope)

    /** Those that the user may see. */
    val parts: List<Part> =
        listOfNotNull(Part.LIVE.takeIf { live != null }, Part.RECORDINGS.takeIf { recordings != null })
    private val chosen = MutableStateFlow(parts.firstOrNull())
    private val pictures = cameras.stills
    private var isVisible = false

    /** The part that the user sees. Null when they may see none. */
    val part: StateFlow<Part?> = chosen.asStateFlow()

    /** Has the still of this camera by its ID. It stands in for the live picture until that is here. */
    val stills: StateFlow<Map<String, Still>> = pictures.state

    override suspend fun whileShown() {
        isVisible = true
        begin()
        try {
            everySecond {
                val isRecorded = chosen.value == Part.RECORDINGS
                if (isRecorded) recordings?.update()
                // The still is not seen with the others.
                if (isRecorded || live?.state?.value == LiveState.Live) {
                    pictures.leave(this)
                } else {
                    pictures.see(this, listOf(camera.id))
                }
            }
        } finally {
            isVisible = false
            pictures.leave(this)
            end()
        }
    }

    /** Goes to another [part]. What the user no longer sees ends. */
    fun show(part: Part) {
        if (part !in parts || part == chosen.value) return
        end()
        chosen.value = part
        if (isVisible) begin()
    }

    private fun begin() = when (chosen.value) {
        Part.LIVE -> live?.start()
        Part.RECORDINGS -> recordings?.recorded?.show()
        null -> Unit
    }

    private fun end() {
        live?.stop()
        recordings?.leave()
    }

    override fun close() {
        end()
        scope.cancel()
    }
}
