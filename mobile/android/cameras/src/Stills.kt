package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.ui.drawing.durationText
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** The last picture of a camera, or why there is none. */
sealed interface Still {
    /** The user always sees the time with it. */
    class Picture(val jpeg: ByteArray, val capturedAt: Instant) : Still {
        /** "3 h 10 min ago". The server keeps the last picture for a day, also of a camera that is offline. */
        fun age(now: Instant): String = "${durationText(Duration.between(capturedAt, maxOf(capturedAt, now)))} ago"
    }

    data class Missing(val message: String) : Still

    /** What stands above a [sentence] that says why there is no live picture. The same is not said twice. */
    fun above(sentence: String?): Still {
        val isSaid = this is Missing && (message == StillText.NONE || message == "${StillText.EMPTY} $sentence")
        return if (sentence != null && isSaid) Missing(StillText.EMPTY) else this
    }
}

/**
 * The stills of the cameras in sight, for all screens. It asks for a few at a time, and for one that is missing
 * not before the server allows it, and never at once.
 *
 * Call it only from the thread that [scope] runs on.
 */
class Stills(private val api: CamerasApi, private val scope: CoroutineScope, private val clock: Clock) {
    private val current = MutableStateFlow(emptyMap<String, Still>())
    private val notBefore = mutableMapOf<String, Instant>()
    private val loading = mutableSetOf<String>()
    private var inSight = emptyList<String>()

    /** The screen that shows those in sight. */
    private var screen: Any? = null

    /** By the ID of the camera. One that waits for its first answer is not here. */
    val state: StateFlow<Map<String, Still>> = current.asStateFlow()

    /** Without the permission for live view the server refuses every still, so nobody asks for one. */
    var isAllowed = true
        set(value) {
            if (field == value) return
            field = value
            current.value = emptyMap()
            notBefore.clear()
            loadDue()
        }

    /** The [cameras] that the user sees on a [screen], and no others. Called every second. */
    fun see(screen: Any, cameras: List<String>) {
        this.screen = screen
        inSight = cameras
        loadDue()
    }

    /** The user went away from the [screen], perhaps to another one with cameras. */
    fun leave(screen: Any) {
        if (this.screen == screen) see(screen, emptyList())
    }

    private fun loadDue() {
        if (!isAllowed) {
            current.value = inSight.associateWith { Still.Missing(StillText.NO_PERMISSION) }
            return
        }
        for (camera in inSight) {
            if (loading.size >= MAX_LOADING) return
            if (camera !in loading && isDue(camera)) load(camera)
        }
    }

    private fun isDue(camera: String): Boolean = clock.instant() >= (notBefore[camera] ?: Instant.MIN)

    private fun load(camera: String) {
        loading += camera
        scope.launch {
            val answer = attempt { api.still(camera) }
            ensureActive()
            loading -= camera
            answer.fold(
                onSuccess = { show(camera, it.still, it.wait) },
                onFailure = { show(camera, missing(it as ApiException), it.wait) },
            )
            loadDue()
        }
    }

    private fun show(camera: String, still: Still, wait: Duration?) {
        if (!isAllowed) return
        notBefore[camera] = clock.instant() + (wait?.coerceAtLeast(SHORTEST_WAIT) ?: REFRESH)
        // A picture with its time says more than why there is no newer one.
        if (still is Still.Missing && current.value[camera] is Still.Picture) return
        current.update { all ->
            val others = all - camera
            val surplus = others.keys.filter { it !in inSight }.take(maxOf(0, others.size + 1 - MAX_KEPT))
            others - surplus.toSet() + (camera to still)
        }
        notBefore.keys.retainAll(current.value.keys)
    }

    private fun missing(failure: ApiException) =
        Still.Missing(if (failure is ApiException.ServerUnavailable) StillText.BUSY else StillText.NONE)

    private val ApiException.wait: Duration?
        get() = (this as? ApiException.ServerUnavailable)?.retryAfterSeconds?.let(Duration::ofSeconds)

    private companion object {
        const val MAX_LOADING = 4

        /** The phone keeps no more pictures, except those in sight. The oldest one goes first. */
        const val MAX_KEPT = 60
        val REFRESH: Duration = Duration.ofMinutes(1)
        val SHORTEST_WAIT: Duration = Duration.ofSeconds(5)
    }
}
