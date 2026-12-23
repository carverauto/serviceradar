package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraAccess
import com.serviceradar.mobile.cameras.CameraMedia
import com.serviceradar.mobile.cameras.CamerasApi
import com.serviceradar.mobile.cameras.LiveCamera
import com.serviceradar.mobile.cameras.LiveSessions
import com.serviceradar.mobile.cameras.LiveState
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.cameras.Stills
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.explore.everySecond
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import kotlin.random.Random
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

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

/** A camera with its picture, live or recorded, and the day of its recordings. */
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
    private var isDayShown = false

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
                if (isRecorded || isDayShown) recordings?.update()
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

    /** The user sees the day of the recordings, also below the live picture. */
    fun showDay() {
        isDayShown = true
        recordings?.recorded?.show()
    }

    /** Shows the recording of a [time] of the day. After the live picture it plays by itself. */
    fun jumpTo(time: Instant) {
        val wasLive = chosen.value == Part.LIVE
        show(Part.RECORDINGS)
        recordings?.jumpTo(time)
        if (wasLive) recordings?.play()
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
