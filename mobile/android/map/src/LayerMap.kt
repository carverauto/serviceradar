package com.serviceradar.mobile.map

import android.content.ComponentCallbacks2
import android.content.res.Configuration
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
import com.serviceradar.mobile.core.map.MapDrawer
import com.serviceradar.mobile.core.map.MapDrawing
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapPalette
import kotlinx.coroutines.Dispatchers

/**
 * Draws the layers of a map panel over the bundled country outline, or over [tiles] when there is an address.
 *
 * The map starts at [camera], or shows all rows when that is null, until the user moves it. A tap on a cluster zooms
 * in; a tap on a row of a layer that has a sheet calls [onTap] with the layer and the number of the row. A screen
 * reader says the [description].
 */
@Composable
fun LayerMap(
    layers: List<MapLayerRows>,
    camera: MapCamera?,
    palette: MapPalette,
    tiles: String?,
    description: String,
    onTap: (MapLayerRows, Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val engine = remember { MapEngine(context) }
    SideEffect {
        engine.onTap = onTap
        // MapLibre would describe its gestures instead, and Compose cannot replace what a view says.
        engine.view.contentDescription = description
    }

    val drawer = remember { MapDrawer(Dispatchers.Default) }
    var drawing by remember { mutableStateOf<MapDrawing?>(null) }
    LaunchedEffect(layers, palette, tiles) {
        drawing = drawer.draw(layers, palette, tiles, MAP_ASSETS)
    }
    LaunchedEffect(drawing, camera) { drawing?.let { engine.show(it, camera) } }

    DisposableEffect(engine) {
        val memory = LowMemory(engine)
        context.registerComponentCallbacks(memory)
        onDispose {
            context.unregisterComponentCallbacks(memory)
            engine.destroy()
        }
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(engine, lifecycle) {
        // A new observer first gets the events that led to the current state.
        val observer = LifecycleEventObserver { _, event -> engine.follow(event.targetState) }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            engine.follow(Lifecycle.State.CREATED)
        }
    }
    AndroidView(factory = { engine.view }, modifier = modifier)
}

/** Hands the warnings of the system about memory to the map, which then drops what it can load again. */
private class LowMemory(private val engine: MapEngine) : ComponentCallbacks2 {
    override fun onTrimMemory(level: Int) {
        if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) engine.view.onLowMemory()
    }

    override fun onConfigurationChanged(newConfig: Configuration) = Unit

    @Deprecated("The system calls onTrimMemory as well.")
    override fun onLowMemory() = engine.view.onLowMemory()
}

/** The files of mobile/map in the app's assets. */
private const val MAP_ASSETS = "asset://map"
