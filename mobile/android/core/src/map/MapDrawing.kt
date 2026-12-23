package com.serviceradar.mobile.core.map

/**
 * A layer with the rows loaded for it so far.
 *
 * Keep the instance while its rows stay the same: a new instance means new rows, which are drawn again.
 */
class MapLayerRows(val layer: MapLayer, val rows: MapRows)

class DrawnLayer(val source: MapLayerRows, val features: MapFeatures)

/** Everything the map engine needs. Making one takes noticeable time, so do it away from the main thread. */
class MapDrawing private constructor(
    val style: String,
    val layers: List<DrawnLayer>,
    /** The area that shows all rows, or null when there are none. */
    val bounds: MapBounds?,
    private val palette: MapPalette,
) {
    companion object {
        /** Takes the layers that have not changed from [previous]. [tiles] is the address of a background map, if any. */
        fun of(
            layers: List<MapLayerRows>,
            palette: MapPalette,
            tiles: String?,
            assets: String,
            previous: MapDrawing?,
        ): MapDrawing {
            val reusable = previous?.takeIf { it.palette === palette }?.layers.orEmpty()
            val drawn = layers.map { source ->
                reusable.find { it.source === source }
                    ?: DrawnLayer(source, MapFeatures.of(source.layer, source.rows, palette))
            }
            return MapDrawing(
                mapStyle(layers.map { it.layer }, palette, tiles, assets),
                drawn,
                MapBounds.around(drawn.mapNotNull { it.features.bounds }),
                palette,
            )
        }
    }
}
