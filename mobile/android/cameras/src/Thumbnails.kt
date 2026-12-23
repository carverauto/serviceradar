package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import java.time.Clock
import java.time.Duration
import java.time.Instant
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
 * The small pictures of recorded blocks: the one for the place of the finger on the timeline, and those that stand beside
 * the day. It loads one at a time, first for the finger, and leaves out what the user has passed. A busy server gets no
 * request until the time it said.
 */
internal class Thumbnails(
    private val camera: String,
    private val api: CamerasApi,
    private val scope: CoroutineScope,
    private val clock: Clock,
) {
    private val current = MutableStateFlow<Thumbnail?>(null)
    private val beside = MutableStateFlow(emptyMap<String, Thumbnail.Picture>())

    /** By block. Null for one that has no picture. */
    private val kept = LinkedHashMap<String, Thumbnail.Picture?>()
    private var wanted: String? = null
    private var seen = emptyList<String>()
    private var notBefore = Instant.MIN
    private var loading: Job? = null

    /** Null while the picture is not here, or when there is none. */
    val state: StateFlow<Thumbnail?> = current.asStateFlow()

    /** Of the blocks the user sees, those that are here. */
    val pictures: StateFlow<Map<String, Thumbnail.Picture>> = beside.asStateFlow()

    /** Shows the picture of a [block], or nothing. */
    fun show(block: String?) {
        wanted = block
        update()
        load()
    }

    /** The user sees the places of the pictures of these [blocks], and no others. */
    fun see(blocks: List<String>) {
        seen = blocks
        update()
        load()
    }

    /** Loads what is missing. */
    fun load() {
        if (loading?.isActive != true && next() != null) loading = scope.launch { loadNext() }
    }

    /** Asks for nothing more until the next call. */
    fun pause() {
        wanted = null
        update()
        loading?.cancel()
        loading = null
    }

    private fun next(): String? = wanted?.takeIf { it !in kept } ?: seen.find { it !in kept }

    private fun update() {
        val block = wanted
        val isBusy = block != null && block !in kept && clock.instant() < notBefore
        current.value = if (isBusy) Thumbnail.Busy else kept[block]
        beside.value = seen.mapNotNull { at -> kept[at]?.let { at to it } }.toMap()
    }

    private suspend fun loadNext() {
        while (next() != null) {
            delay(maxOf(0, Duration.between(maxOf(notBefore, Instant.EPOCH), clock.instant()).negated().toMillis()))
            val block = next() ?: break
            val answer = attempt { api.thumbnail(camera, block) }
            when (val refusal = answer.exceptionOrNull()) {
                is ApiException.ServerUnavailable ->
                    notBefore = clock.instant().plusSeconds(maxOf(1, refusal.retryAfterSeconds ?: USUAL_WAIT_SECONDS))

                else -> keep(block, answer.getOrNull())
            }
            update()
        }
    }

    private fun keep(block: String, jpeg: ByteArray?) {
        if (kept.size >= MAX_KEPT) kept.keys.find { it !in seen }?.let(kept::remove)
        kept[block] = jpeg?.let(Thumbnail::Picture)
    }

    private companion object {
        const val MAX_KEPT = 100

        /** When the server does not say how long to wait. */
        const val USUAL_WAIT_SECONDS = 5L
    }
}
