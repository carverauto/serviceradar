package com.serviceradar.mobile.uitests

import android.content.Intent
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import com.serviceradar.mobile.core.map.MapPalette
import com.serviceradar.mobile.map.LayerMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertTrue
import org.junit.Test
import org.maplibre.android.maps.MapView

class LateMapTest {
    private val app = UiTests.running

    /** Any other change on the screen would start the map too, so the test only waits after it added the map. */
    @Test
    fun startsWhenNothingElseChangesOnTheScreen() {
        val start = Intent().setClassName(app.targetContext, "com.serviceradar.mobile.MainActivity")
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        val activity = app.startActivitySync(start) as ComponentActivity
        var isMapShown by mutableStateOf(false)
        val isAdded = CountDownLatch(1)
        app.runOnMainSync {
            activity.setContent {
                // Its size does not depend on the map, so Compose gives the map a size only while it draws.
                Box(Modifier.fillMaxSize()) {
                    // The first view of a window makes Android lay it out, which would give the map a size in time.
                    AndroidView(::View, Modifier.size(1.dp))
                    Box(Modifier.size(200.dp)) {
                        if (isMapShown) {
                            LayerMap(
                                layers = emptyList(),
                                camera = null,
                                palette = MapPalette.Light,
                                tiles = null,
                                description = "Map",
                                onTap = { _, _ -> },
                                modifier = Modifier.fillMaxSize(),
                            )
                            SideEffect { isAdded.countDown() }
                        }
                    }
                }
            }
        }
        app.uiAutomation.waitForIdle(QUIET_MS, PATIENCE_MS)
        app.runOnMainSync { isMapShown = true }
        assertTrue("the map was not added", isAdded.await(PATIENCE_MS, TimeUnit.MILLISECONDS))

        // MapLibre hands out its map once the view has a surface.
        val isStarted = CountDownLatch(1)
        app.runOnMainSync { mapIn(activity.window.decorView)?.getMapAsync { isStarted.countDown() } }
        assertTrue("the map did not start", isStarted.await(PATIENCE_MS, TimeUnit.MILLISECONDS))
        app.runOnMainSync { activity.finish() }
    }

    private fun mapIn(view: View): MapView? = when (view) {
        is MapView -> view
        is ViewGroup -> (0 until view.childCount).firstNotNullOfOrNull { mapIn(view.getChildAt(it)) }
        else -> null
    }

    private companion object {
        const val QUIET_MS = 500L
        const val PATIENCE_MS = 20_000L
    }
}
