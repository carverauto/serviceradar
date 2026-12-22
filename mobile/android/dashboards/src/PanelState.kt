package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.NoRows
import java.time.Instant

/** The [result] always belongs to the inputs in use. A [failure] is about the last request. */
data class PanelState(
    val result: PanelResult? = null,
    /** Also while a layer is on its way. */
    val loading: Boolean = false,
    val failure: ApiException? = null,
    /** The layers of a map that this app can draw, by ID. */
    val layers: Map<String, LayerState> = emptyMap(),
) {
    private val failures: List<ApiException>
        get() = listOfNotNull(failure) + layers.values.mapNotNull { it.failure }

    /** The server no longer has the panel or one of its layers. */
    internal val isGone: Boolean
        get() = failures.any { it is ApiException.NotFound }

    /** The longest pause in seconds that the server asked for. */
    internal val pause: Long?
        get() = failures.mapNotNull { (it as? ApiException.ServerUnavailable)?.retryAfterSeconds }.maxOrNull()
}

/** One layer of a map. Each is loaded by itself. */
data class LayerState(
    /** Stays the same instance while the rows do. Has no rows before the first answer, or after an error. */
    val drawn: MapLayerRows,
    /** When the server had these rows. Null before the first answer. */
    val loadedAt: Instant? = null,
    val isTruncated: Boolean = false,
    val unplaced: Int = 0,
    /** Why the server has no rows. */
    val error: PanelError? = null,
    /** Why the last request failed. The rows are then from one before it. */
    val failure: ApiException? = null,
) {
    constructor(layer: MapLayer) : this(MapLayerRows(layer, NoRows))

    /** The state after an answer for [layer], to a request made with the panel's answer of [time]. */
    internal fun after(layer: MapLayer, result: LayerResult, time: Instant): LayerState = when (result) {
        is LayerResult.Rows ->
            LayerState(MapLayerRows(layer, result.table), time, result.isTruncated, result.unplaced)

        is LayerResult.Failed -> LayerState(layer).copy(loadedAt = time, error = result.error)
    }
}
