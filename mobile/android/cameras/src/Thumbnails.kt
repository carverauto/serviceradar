package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.dashboards.attempt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * The small picture for the place of the finger on the timeline. A finger is faster than the network, so it loads
 * one at a time and leaves out those the finger has passed.
 */
internal class Thumbnails(private val camera: String, private val api: CamerasApi, private val scope: CoroutineScope) {
    private val current = MutableStateFlow<ByteArray?>(null)

    /** By block. Null for one that has no picture. */
    private val kept = LinkedHashMap<String, ByteArray?>()
    private var wanted: String? = null
    private var loading: Job? = null

    /** Null while the picture is not here, or when there is none. */
    val state: StateFlow<ByteArray?> = current.asStateFlow()

    /** Shows the picture of a [block], or nothing. */
    fun show(block: String?) {
        wanted = block
        current.value = kept[block]
        if (loading?.isActive != true) loading = scope.launch { loadWanted() }
    }

    private suspend fun loadWanted() {
        while (true) {
            val block = wanted?.takeIf { it !in kept } ?: return
            val picture = attempt { api.thumbnail(camera, block) }.getOrNull()
            if (kept.size >= MAX_KEPT) kept.remove(kept.keys.first())
            kept[block] = picture
            if (block == wanted) current.value = picture
        }
    }

    private companion object {
        const val MAX_KEPT = 100
    }
}
