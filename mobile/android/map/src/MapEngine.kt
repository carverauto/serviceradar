package com.serviceradar.mobile.map

import android.content.Context
import android.graphics.RectF
import android.view.MotionEvent
import android.view.View
import androidx.lifecycle.Lifecycle
import com.serviceradar.mobile.core.map.DrawnLayer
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

    /** What each source of [style] contains. Taps are resolved against it, since the map shows these rows. */
    private val sent = mutableMapOf<String, DrawnLayer>()

    /** The camera or the bounds the map was last moved to. */
    private var place: Any? = null
    private var movedByUser = false

    /** How far [view] has come in its life. It is destroyed when this is [Lifecycle.State.DESTROYED]. */
    private var state = Lifecycle.State.CREATED

    /**
     * The map gets its surface just before a window is drawn, but Compose may give it a size only while drawing.
     * Without another frame it would stay empty. And a map shown before it had a size could not fit its rows yet.
     */
    private val layoutListener = View.OnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
        view.postInvalidateOnAnimation()
        if (place == null) update()
    }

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
        view.addOnLayoutChangeListener(layoutListener)
        view.onCreate(null)
        view.getMapAsync(::start)
    }

    fun show(drawing: MapDrawing, camera: MapCamera?) {
        this.drawing = drawing
        this.camera = camera
        update()
    }

    /** Brings [view] to [target] one step at a time, as an activity would, but never beyond resumed or stopped. */
    fun follow(target: Lifecycle.State) {
        if (state == Lifecycle.State.DESTROYED) return
        if (state < Lifecycle.State.STARTED && target >= Lifecycle.State.STARTED) {
            view.onStart()
            state = Lifecycle.State.STARTED
        }
        if (state == Lifecycle.State.STARTED && target == Lifecycle.State.RESUMED) {
            view.onResume()
            state = Lifecycle.State.RESUMED
        }
        if (state == Lifecycle.State.RESUMED && target < Lifecycle.State.RESUMED) {
            view.onPause()
            state = Lifecycle.State.STARTED
        }
        if (state == Lifecycle.State.STARTED && target < Lifecycle.State.STARTED) {
            view.onStop()
            state = Lifecycle.State.CREATED
        }
    }

    fun destroy() {
        follow(Lifecycle.State.CREATED)
        if (state == Lifecycle.State.DESTROYED) return
        state = Lifecycle.State.DESTROYED
        map = null
        style = null
        sent.clear()
        drawing = null
        camera = null
        onTap = { _, _ -> }
        view.setOnTouchListener(null)
        view.removeOnLayoutChangeListener(layoutListener)
        view.onDestroy()
    }

    private fun start(map: MapLibreMap) {
        if (state == Lifecycle.State.DESTROYED) return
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
                if (state != Lifecycle.State.DESTROYED && requestedStyle == drawing.style) {
                    style = it
                    update()
                }
            }
        }
        val style = style ?: return
        for (layer in drawing.layers) {
            val id = layer.source.layer.id
            if (sent[id]?.features === layer.features) continue
            val source = style.getSourceAs<GeoJsonSource>(id) ?: continue
            source.setGeoJson(layer.features.geoJson)
            sent[id] = layer
        }
    }

    private fun move(map: MapLibreMap, drawing: MapDrawing) {
        val next = camera ?: drawing.bounds ?: return
        if (movedByUser || next == place) return
        val start = camera
        val bounds = drawing.bounds
        // Fitting bounds needs a map larger than the space around them.
        val padding = (FIT_PADDING_DP * density).toInt()
        if (start == null && (view.width <= 2 * padding || view.height <= 2 * padding)) return
        place = next
        if (start != null) {
            map.moveCamera(CameraUpdateFactory.newLatLngZoom(LatLng(start.latitude, start.longitude), start.zoom))
        } else if (bounds != null) {
            val area = LatLngBounds.from(bounds.north, bounds.east, bounds.south, bounds.west)
            map.moveCamera(CameraUpdateFactory.newLatLngBounds(area, padding))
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
        // For a moment after new rows arrived, the map still shows the ones before them.
        val shown = sent[source.layer.id]?.source ?: return false
        val row = feature.getNumberProperty(MapFeatures.ROW)?.toInt() ?: return false
        if (row in 0 until shown.rows.count) onTap(shown, row)
        return true
    }

    private fun zoomInto(map: MapLibreMap, sourceId: String, cluster: Feature) {
        val center = cluster.geometry() as? Point ?: return
        val zoom = style?.getSourceAs<GeoJsonSource>(sourceId)?.getClusterExpansionZoom(cluster) ?: return
        if (zoom < 0) return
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
