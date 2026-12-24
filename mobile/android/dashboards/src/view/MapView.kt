package com.serviceradar.mobile.dashboards.view

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.map.MapCamera
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapLinkType
import com.serviceradar.mobile.core.map.MapRows
import com.serviceradar.mobile.core.map.text
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.DashboardsApi
import com.serviceradar.mobile.dashboards.LayerState
import com.serviceradar.mobile.dashboards.MapData
import com.serviceradar.mobile.dashboards.PanelError
import com.serviceradar.mobile.dashboards.PanelState
import com.serviceradar.mobile.dashboards.WebPath

/** A map, and the same rows as a list for who cannot see or use it. */
data class MapView(
    /** Null shows all rows. */
    val camera: MapCamera?,
    /** From the lowest to the uppermost. Also those without rows, so that the style stays the same. */
    val layers: List<Layer>,
) {
    /** What a screen reader says in place of the map. */
    val description: String
        get() = "Map. " + layers.joinToString(" ") { "${it.title}: ${count(it.count, "row")}." }

    /** The layers for a list: first those with details, and of these the uppermost, which matters most. */
    val listed: List<Layer>
        get() = layers.asReversed().sortedBy { it.drawn.layer.sheet == null }

    /** The layer with the [rows] that the user tapped, also when newer ones have arrived since. Null when it is gone. */
    fun layer(rows: MapLayerRows): Layer? = layers.find { it.drawn.layer.id == rows.layer.id }?.copy(drawn = rows)

    /** The rows of one layer in words. They are made one by one, because there can be many. */
    data class Layer(val drawn: MapLayerRows, private val formats: Formats) {
        private val sheet = drawn.layer.sheet

        val title: String = words(drawn.layer.id)

        val count: Int
            get() = drawn.rows.count

        /** The title and the fields that the author chose, and what gives the row its colour. */
        fun row(index: Int): RowView {
            val fields = fields.map { RowView.Field(words(it), text(drawn.rows, it, index)) }
            return RowView(
                title = titleField?.let { drawn.rows.text(it, index) }?.ifBlank { null } ?: "$title ${index + 1}",
                detail = fields.take(DETAIL_COLUMNS).joinToString(", ") { "${it.label}: ${it.value}" }.ifEmpty { null },
                fields = fields,
            )
        }

        /** Null when the row leads nowhere. */
        fun link(index: Int): MapLink? {
            val link = sheet?.link ?: return null
            return drawn.rows.text(link.field, index)?.let { MapLink.of(link.type, it) }
        }

        private val titleField: String?
            get() = sheet?.titleField ?: (drawn.layer as? MapLayer.Labels)?.textField

        private val fields: List<String>
            get() {
                val chosen = sheet?.fields.orEmpty()
                // A colour alone says nothing to some users.
                val colored = drawn.layer.colorField?.takeIf { it !in chosen && it != titleField }
                return listOfNotNull(colored) + chosen
            }

        private fun text(rows: MapRows, field: String, index: Int): String =
            when (val value = rows.value(field, index)) {
                is Boolean -> if (value) "Yes" else "No"
                is String -> formats.dateTime(value).ifEmpty { NO_VALUE }
                else -> rows.text(field, index) ?: NO_VALUE
            }
    }

    internal companion object {
        fun body(map: MapData, state: PanelState, formats: Formats): PanelView.Body {
            val layers = map.drawable.mapNotNull { layer -> state.layers[layer.id]?.let { Layer(it.drawn, formats) } }
            if (map.drawable.isNotEmpty()) return PanelView.Body.Map(MapView(map.camera, layers))
            val newer = map.layers.filterIsInstance<MapData.Layer.Unsupported>().map(::unsupported)
            if (newer.isEmpty()) return PanelView.Body.Message(NO_DATA)
            return PanelView.Body.Message(newer.joinToString("\n"), opensInBrowser = true)
        }

        /** What is missing on the map, with the name of the layer when there are more. */
        fun notes(
            map: MapData,
            state: PanelState,
            formats: Formats,
            describe: (ApiException) -> String,
        ): List<String> {
            val omitted = "Not all layers are shown, because a map can have at most ${MapData.MAX_LAYERS}."
                .takeIf { map.omittedLayers > 0 }
            if (map.drawable.isEmpty()) return listOfNotNull(omitted)
            val notes = map.layers.flatMap { layer ->
                when (layer) {
                    is MapData.Layer.Unsupported -> listOf(unsupported(layer))

                    is MapData.Layer.Drawable -> {
                        val prefix = if (map.layers.size > 1) "${words(layer.layer.id)}: " else ""
                        val shown = state.layers[layer.layer.id] ?: return@flatMap emptyList()
                        notes(shown, formats, describe).map { prefix + it }
                    }
                }
            }
            val isEmpty = map.drawable.all { layer ->
                state.layers[layer.id]?.let { it.isComplete && it.drawn.rows.count == 0 && it.unplaced == 0 } == true
            }
            return notes + listOfNotNull(omitted, "There is nothing to show on this map.".takeIf { isEmpty })
        }

        private fun notes(layer: LayerState, formats: Formats, describe: (ApiException) -> String): List<String> {
            val loadedAt = layer.loadedAt
            val failure = layer.failure?.let(describe)
            return listOfNotNull(
                if (loadedAt == null) failure else failure?.let { "Data from ${formats.time(loadedAt)}. $it" },
                layer.error?.message,
                "Not all rows are shown, because there are too many.".takeIf { layer.isTruncated },
                when (val missing = layer.unplaced) {
                    0 -> null
                    1 -> "1 row is not shown, because it has no position."
                    else -> "$missing rows are not shown, because they have no position."
                },
            )
        }

        fun canRetry(state: PanelState): Boolean =
            state.layers.values.any { it.failure != null || it.error?.code == PanelError.Code.QUERY_FAILED }

        private fun unsupported(layer: MapData.Layer.Unsupported) =
            "This app cannot show the map layer \"${words(layer.id)}\" of the type \"${layer.type}\" yet."
    }
}

private val LayerState.isComplete: Boolean
    get() = loadedAt != null && error == null && failure == null

private val MapLayer.colorField: String?
    get() = when (this) {
        is MapLayer.Points -> fill.field
        is MapLayer.Labels -> color.field
        is MapLayer.Lines -> color.field
    }

/** The name of a field or a layer as people write it: "ap_count" is "Ap count". */
private fun words(name: String): String =
    name.replace('_', ' ').replace('-', ' ').trim().replaceFirstChar { it.uppercase() }

private fun count(number: Int, noun: String): String = if (number == 1) "1 $noun" else "$number ${noun}s"

/** Where a row of a map leads. */
sealed interface MapLink {
    /** What the button says. */
    val label: String

    data class Device(val uid: String) : MapLink {
        override val label = "Open device"
    }

    data class Alert(val id: String) : MapLink {
        override val label = "Open alert"
    }

    data class OfDashboard(val type: DashboardType, val id: String) : MapLink {
        override val label = "Open dashboard"
    }

    companion object {
        private val UUID = Regex("[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")

        /** Null when [id] is not an ID. */
        internal fun of(type: MapLinkType, id: String): MapLink? {
            if (!WebPath.isId(id)) return null
            return when (type) {
                MapLinkType.DEVICE -> Device(id)

                MapLinkType.ALERT -> Alert(id)

                // Packages are known by a name, and all others by a number.
                MapLinkType.DASHBOARD ->
                    if (!DashboardsApi.isSegment(id)) {
                        null
                    } else {
                        OfDashboard(if (UUID.matches(id)) DashboardType.AUTHORED else DashboardType.PACKAGE, id)
                    }
            }
        }
    }
}
