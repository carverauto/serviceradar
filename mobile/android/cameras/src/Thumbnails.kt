package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** What stands under the finger on the timeline. */
sealed interface Thumbnail {
    class Picture(val jpeg: ByteArray) : Thumbnail

    /** The app asks again when the server allows it. */
    data object Busy : Thumbnail
}

/**
 * The small picture for the place of the finger on the timeline. A finger is faster than the network, so it loads
 * one at a time and leaves out those the finger has passed. A busy server gets no request until the time it said.
 */
internal class Thumbnails(private val camera: String, private val api: CamerasApi, private val scope: CoroutineScope) {
    private val current = MutableStateFlow<Thumbnail?>(null)

    /** By block. Null for one that has no picture. */
    private val kept = LinkedHashMap<String, Thumbnail.Picture?>()
    private var wanted: String? = null
    private var isBusy = false
    private var loading: Job? = null

    /** Null while the picture is not here, or when there is none. */
    val state: StateFlow<Thumbnail?> = current.asStateFlow()

    /** Shows the picture of a [block], or nothing. */
    fun show(block: String?) {
        wanted = block
        update()
        if (loading?.isActive != true) loading = scope.launch { loadWanted() }
    }

    private fun update() {
        val block = wanted
        current.value = if (isBusy && block != null && block !in kept) Thumbnail.Busy else kept[block]
    }

    private suspend fun loadWanted() {
        while (true) {
            val block = wanted?.takeIf { it !in kept } ?: break
            val answer = attempt { api.thumbnail(camera, block) }
            val refusal = answer.exceptionOrNull() as? ApiException.ServerUnavailable
            isBusy = refusal != null
            if (refusal == null) keep(block, answer.getOrNull())
            update()
            if (refusal != null) delay(maxOf(1, refusal.retryAfterSeconds ?: USUAL_WAIT_SECONDS) * MILLIS)
        }
        isBusy = false
    }

    private fun keep(block: String, jpeg: ByteArray?) {
        if (kept.size >= MAX_KEPT) kept.remove(kept.keys.first())
        kept[block] = jpeg?.let(Thumbnail::Picture)
    }

    private companion object {
        const val MAX_KEPT = 100
        const val MILLIS = 1_000L

        /** When the server does not say how long to wait. */
        const val USUAL_WAIT_SECONDS = 5L
    }
}
