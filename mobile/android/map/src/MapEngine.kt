package com.serviceradar.mobile.map

import android.content.Context
import android.graphics.RectF
import android.view.MotionEvent
import com.serviceradar.mobile.core.map.MAX_MAP_ZOOM
import com.serviceradar.mobile.core.map.MapCamera
import com.serviceradar.mobile.core.map.MapDrawing
import com.serviceradar.mobile.core.map.MapFeatures
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.TapTarget
import com.serviceradar.mobile.core.map.tapTargets
import org.maplibre.android.MapLibre
import org.maplibre.android.camera.CameraUpdateFactory
import org.maplibre.android.geometry.LatLng
import org.maplibre.android.geometry.LatLngBounds
import org.maplibre.android.maps.MapLibreMap
import org.maplibre.android.maps.MapLibreMap.OnCameraMoveStartedListener
import org.maplibre.android.maps.MapLibreMapOptions
import org.maplibre.android.maps.MapView
import org.maplibre.android.maps.Style
import org.maplibre.android.style.sources.GeoJsonSource
import org.maplibre.geojson.Feature
import org.maplibre.geojson.Point

/** Brings a MapLibre map to the state of the latest [MapDrawing]. Used on the main thread only. */
internal class MapEngine(context: Context) {
    val view: MapView

    var onTap: (MapLayerRows, Int) -> Unit = { _, _ -> }

    private val density = context.resources.displayMetrics.density
    private var map: MapLibreMap? = null
    private var drawing: MapDrawing? = null
    private var camera: MapCamera? = null

    private var requestedStyle: String? = null
    private var style: Style? = null

    /** What each source of [style] contains. */
    private val sent = mutableMapOf<String, MapFeatures>()

    /** The camera or the bounds the map was last moved to. */
    private var place: Any? = null
    private var movedByUser = false

    init {
        MapLibre.getInstance(context)
        val options = MapLibreMapOptions.createFromAttributes(context)
            .rotateGesturesEnabled(false)
            .tiltGesturesEnabled(false)
            .compassEnabled(false)
            .logoEnabled(false)
            .attributionEnabled(false)
        view = MapView(context, options)
        view.setOnTouchListener { view, event ->
            // One finger scrolls the page around the map. Without this, nobody gets past a map that fills the screen.
            map?.uiSettings?.isScrollGesturesEnabled = event.pointerCount > 1
            val isSecondFinger = event.actionMasked == MotionEvent.ACTION_POINTER_DOWN
            if (isSecondFinger) view.parent?.requestDisallowInterceptTouchEvent(true)
            false
        }
        // The map gets its surface just before a window is drawn, but Compose may give it a size only while drawing.
        // Without another frame it would stay empty.
        view.addOnLayoutChangeListener { view, _, _, _, _, _, _, _, _ -> view.postInvalidateOnAnimation() }
        view.onCreate(null)
        view.getMapAsync(::start)
    }

    fun show(drawing: MapDrawing, camera: MapCamera?) {
        this.drawing = drawing
        this.camera = camera
        update()
    }

    private fun start(map: MapLibreMap) {
        this.map = map
        map.setMaxZoomPreference(MAX_MAP_ZOOM)
        map.addOnCameraMoveStartedListener { reason ->
            if (reason == OnCameraMoveStartedListener.REASON_API_GESTURE) movedByUser = true
        }
        map.addOnMapClickListener { tapped(map, it) }
        update()
    }

    private fun update() {
        val map = map ?: return
        val drawing = drawing ?: return
        move(map, drawing)
        if (drawing.style != requestedStyle) {
            requestedStyle = drawing.style
            style = null
            sent.clear()
            map.setStyle(Style.Builder().fromJson(drawing.style)) {
                style = it
                update()
            }
        }
        val style = style ?: return
        for (layer in drawing.layers) {
            val id = layer.source.layer.id
            if (sent[id] === layer.features) continue
            style.getSourceAs<GeoJsonSource>(id)?.setGeoJson(layer.features.geoJson)
            sent[id] = layer.features
        }
    }

    private fun move(map: MapLibreMap, drawing: MapDrawing) {
        val next = camera ?: drawing.bounds ?: return
        if (movedByUser || next == place) return
        place = next
        val start = camera
        val bounds = drawing.bounds
        if (start != null) {
            map.moveCamera(CameraUpdateFactory.newLatLngZoom(LatLng(start.latitude, start.longitude), start.zoom))
        } else if (bounds != null) {
            val area = LatLngBounds.from(bounds.north, bounds.east, bounds.south, bounds.west)
            map.moveCamera(CameraUpdateFactory.newLatLngBounds(area, (FIT_PADDING_DP * density).toInt()))
        }
    }

    /** Tries exactly the tapped spot first, then the area of a finger; in both, the uppermost layer wins. */
    private fun tapped(map: MapLibreMap, location: LatLng): Boolean {
        val spot = map.projection.toScreenLocation(location)
        val targets = drawing?.tapTargets.orEmpty()
        return listOf(1f, FINGER_RADIUS_DP * density).any { radius ->
            val area = RectF(spot.x - radius, spot.y - radius, spot.x + radius, spot.y + radius)
            targets.any { hit(map, it, area) }
        }
    }

    private fun hit(map: MapLibreMap, target: TapTarget, area: RectF): Boolean {
        val source = target.source
        val feature = map.queryRenderedFeatures(area, target.styleLayerId).firstOrNull() ?: return false
        if (target.isCluster) {
            zoomInto(map, source.layer.id, feature)
            return true
        }
        val row = feature.getNumberProperty(MapFeatures.ROW).toInt()
        // For a moment after new rows arrived, the map still shows the ones before them.
        if (row < source.rows.count) onTap(source, row)
        return true
    }

    private fun zoomInto(map: MapLibreMap, sourceId: String, cluster: Feature) {
        val center = cluster.geometry() as? Point ?: return
        val zoom = style?.getSourceAs<GeoJsonSource>(sourceId)?.getClusterExpansionZoom(cluster) ?: return
        movedByUser = true
        map.animateCamera(
            CameraUpdateFactory.newLatLngZoom(LatLng(center.latitude(), center.longitude()), zoom.toDouble()),
        )
    }

    private companion object {
        const val FIT_PADDING_DP = 32
        const val FINGER_RADIUS_DP = 22
    }
}
