package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ArrowException
import com.serviceradar.mobile.core.ArrowTable
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.bodyIfOk
import com.serviceradar.mobile.core.double
import com.serviceradar.mobile.core.map.MAX_MAP_ZOOM
import com.serviceradar.mobile.core.map.MapCamera
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.parseObject
import kotlinx.serialization.json.JsonObject

/** What a map panel draws. The rows of each layer are loaded separately. */
data class MapData(
    /** Where the map starts. Null shows all rows. */
    val camera: MapCamera?,
    /** The first one is below the others. At most [MAX_LAYERS], the first of each ID. */
    val layers: List<Layer>,
    /** The layers after the first [MAX_LAYERS], which the map does not show. */
    val omittedLayers: Int = 0,
) : PanelData {
    sealed interface Layer {
        val id: String

        data class Drawable(val layer: MapLayer) : Layer {
            override val id: String
                get() = layer.id
        }

        /** A layer that is newer than this app. */
        data class Unsupported(override val id: String, val type: String) : Layer
    }

    val drawable: List<MapLayer>
        get() = layers.mapNotNull { (it as? Layer.Drawable)?.layer }

    companion object {
        /** The most layers that a map shows. */
        const val MAX_LAYERS = 6

        internal fun decode(data: JsonObject): MapData {
            val layers = data.objects("layers") { layer ->
                MapLayer.parse(layer)?.let(Layer::Drawable) ?: Layer.Unsupported(layer.id("id"), layer.text("type"))
            }.distinctBy(Layer::id)
            return MapData(
                camera = if (data.flag("fit")) null else data.nestedOrNull("view")?.let(::camera),
                layers = layers.take(MAX_LAYERS),
                omittedLayers = (layers.size - MAX_LAYERS).coerceAtLeast(0),
            )
        }

        /** Null when the place is not on the map, so that the map shows all rows. */
        private fun camera(view: JsonObject): MapCamera? {
            fun number(name: String) = view.double(name) ?: malformed()
            val camera = MapCamera(number("longitude"), number("latitude"), number("zoom"))
            val isOnMap = camera.longitude in -180.0..180.0 && camera.latitude in -90.0..90.0
            return camera.takeIf { isOnMap && it.zoom in 0.0..MAX_MAP_ZOOM }
        }
    }
}

/** The answer for one layer: its rows, or why its query failed. */
sealed interface LayerResult {
    class Rows(
        val table: ArrowTable,
        /** There are more rows than the layer may have. */
        val isTruncated: Boolean,
        /** How many rows the server left out because they have no position. */
        val unplaced: Int,
    ) : LayerResult

    class Failed(val error: PanelError) : LayerResult

    companion object {
        internal const val MEDIA_TYPE = "application/vnd.apache.arrow.file"

        private const val OK = 200

        /** The client and the HTTP layer handle these, whatever the body says. */
        private val NOT_REFUSALS = setOf(401, 404, 429, 503)

        /** @throws ApiException when the answer has neither rows nor a reason. */
        internal fun decode(response: HttpResponse): LayerResult {
            // A proxy can answer with the same status and no reason.
            if (response.status != OK && response.status !in NOT_REFUSALS) {
                reason(response.body)?.let { return Failed(it) }
            }
            val table =
                try {
                    ArrowTable.decode(response.bodyIfOk())
                } catch (e: ArrowException) {
                    throw ApiException.Unexpected(null, e)
                }
            return Rows(
                table,
                isTruncated = response.header("x-serviceradar-truncated") == "true",
                unplaced = response.header("x-serviceradar-unplaced")?.toIntOrNull()?.coerceAtLeast(0) ?: 0,
            )
        }

        private fun reason(body: ByteArray): PanelError? = try {
            (parseObject(body)?.get("error") as? JsonObject)?.let(PanelError::decode)
        } catch (_: MalformedException) {
            null
        }
    }
}
