package com.serviceradar.mobile.mapproof

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import com.serviceradar.mobile.core.map.MapPalette
import com.serviceradar.mobile.map.LayerMap

/** Shows that a phone draws the largest map a dashboard may have. See mobile/README.md. */
class MapProofActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent { MaterialTheme { ProofScreen() } }
    }
}

@Composable
private fun ProofScreen() {
    var seed by remember { mutableLongStateOf(1) }
    var dark by remember { mutableStateOf(false) }
    var tapped by remember { mutableStateOf("Tap a point") }
    val layers = remember(seed) { proofLayers(seed) }

    Column(Modifier.safeDrawingPadding().fillMaxSize()) {
        LayerMap(
            layers = layers,
            camera = null,
            palette = if (dark) MapPalette.Dark else MapPalette.Light,
            tiles = null,
            description = "Points and lines",
            onTap = { source, row -> tapped = "${source.layer.id}: ${source.rows.value("name", row)}" },
            modifier = Modifier.weight(1f),
        )
        Text(tapped)
        Row {
            TextButton(onClick = { dark = !dark }) { Text("Light or dark") }
            TextButton(onClick = { seed += 1 }) { Text("New rows") }
        }
    }
}
