package com.serviceradar.mobile.core.map

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/**
 * Makes the drawings of one map, one after the other.
 *
 * The layers of a map arrive one by one, and each asks for a new drawing. A drawing that nobody waits for any more is
 * finished all the same, so without a turn several would fill the memory with the same layers.
 */
class MapDrawer(private val background: CoroutineDispatcher) {
    private val turn = Mutex()
    private var last: MapDrawing? = null

    /** Takes over the layers that have not changed since the drawing before. */
    suspend fun draw(layers: List<MapLayerRows>, palette: MapPalette, tiles: String?, assets: String): MapDrawing =
        turn.withLock {
            withContext(background) { MapDrawing.of(layers, palette, tiles, assets, last).also { last = it } }
        }
}
