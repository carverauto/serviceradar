package com.serviceradar.mobile.map

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.serviceradar.mobile.core.map.MapCamera
import com.serviceradar.mobile.core.map.MapDrawing
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapPalette
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Draws the layers of a map panel over the bundled country outline.
 *
 * The map starts at [camera], or shows all rows when that is null, until the user moves it. A tap on a cluster zooms
 * in; a tap on anything else calls [onTap] with the layer and the number of its row.
 */
@Composable
fun LayerMap(
    layers: List<MapLayerRows>,
    camera: MapCamera?,
    palette: MapPalette,
    onTap: (MapLayerRows, Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val engine = remember { MapEngine(context) }
    SideEffect { engine.onTap = onTap }

    var drawing by remember { mutableStateOf<MapDrawing?>(null) }
    LaunchedEffect(layers, palette) {
        val previous = drawing
        drawing = withContext(Dispatchers.Default) { MapDrawing.of(layers, palette, MAP_ASSETS, previous) }
    }
    LaunchedEffect(drawing, camera) { drawing?.let { engine.show(it, camera) } }

    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        // A new observer first gets the events that led to the current state.
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> engine.view.onStart()
                Lifecycle.Event.ON_RESUME -> engine.view.onResume()
                Lifecycle.Event.ON_PAUSE -> engine.view.onPause()
                Lifecycle.Event.ON_STOP -> engine.view.onStop()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            engine.view.onPause()
            engine.view.onStop()
        }
    }
    AndroidView(factory = { engine.view }, modifier = modifier, onRelease = { it.onDestroy() })
}

/** The files of mobile/map in the app's assets. */
private const val MAP_ASSETS = "asset://map"
