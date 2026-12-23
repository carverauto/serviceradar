package com.serviceradar.mobile.panels

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.PanelRow
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapPalette
import com.serviceradar.mobile.dashboards.Basemap
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.dashboards.view.MapView
import com.serviceradar.mobile.design.Palette
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.map.LayerMap
import com.serviceradar.mobile.ui.LocalPalette

private val MAP_HEIGHT = 320.dp

/** The screens that a row leads to, and which of them the user may see. */
class MapLinks(val canOpen: (MapLink) -> Boolean, val open: (MapLink, title: String) -> Unit)

/**
 * A map, and the same rows in a list for who cannot see the map or finds it too crowded. [chosen] is the row
 * that the user wants to know more about.
 *
 * With [fillsHeight] it takes all the room it is given, which a list of panels does not limit.
 */
@Composable
fun MapPanel(
    map: MapView,
    basemap: Basemap?,
    links: MapLinks,
    chosen: PanelRow?,
    onChoose: (MapView.Layer, Int) -> Unit,
    onClose: () -> Unit,
    fillsHeight: Boolean,
    modifier: Modifier = Modifier,
) {
    var isListOpen by rememberSaveable { mutableStateOf(false) }

    Column(modifier) {
        // The page must stay reachable around the map on a phone that lies on its side.
        val height = minOf(MAP_HEIGHT, LocalConfiguration.current.screenHeightDp.dp * 0.6f)
        MapWindow(
            map,
            basemap,
            onTap = { rows, index -> map.layer(rows)?.let { onChoose(it, index) } },
            if (fillsHeight) Modifier.weight(1f).heightIn(min = height) else Modifier.height(height),
        )
        Text(
            stringResource(R.string.move_map),
            Modifier.padding(top = Spacing.small),
            color = LocalPalette.current.muted,
            style = MaterialTheme.typography.bodySmall,
        )
        TextButton({ isListOpen = true }) { Text(stringResource(R.string.show_as_list)) }
    }
    if (isListOpen) RowList(map.listed, links, onChoose, onClose = { isListOpen = false })
    chosen?.let { row ->
        val openLink = { link: MapLink, title: String ->
            isListOpen = false
            links.open(link, title)
        }
        RowSheet(row, links, openLink, onClose)
    }
}

/** The map while any part of it is on the screen, because it takes much memory. */
@Composable
private fun MapWindow(map: MapView, basemap: Basemap?, onTap: (MapLayerRows, Int) -> Unit, modifier: Modifier) {
    val palette = LocalPalette.current
    val isDark = isSystemInDarkTheme()
    val mapPalette = remember(palette, isDark) { mapPalette(palette, isDark) }
    val layers = remember(map) { map.layers.map { it.drawn } }
    var isVisible by remember { mutableStateOf(false) }
    Box(
        modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(Radius.small))
            .background(palette.subtle)
            .border(1.dp, palette.line, RoundedCornerShape(Radius.small))
            .onGloballyPositioned { isVisible = !it.boundsInWindow().isEmpty },
    ) {
        if (isVisible) {
            LayerMap(
                layers,
                map.camera,
                mapPalette,
                basemap?.tiles(isDark),
                map.description,
                onTap,
                Modifier.matchParentSize(),
            )
        }
        basemap?.let {
            Text(
                it.attribution,
                Modifier.align(Alignment.BottomEnd).background(palette.surface).padding(horizontal = Spacing.xsmall),
                color = palette.muted,
                style = MaterialTheme.typography.bodySmall,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RowList(
    layers: List<MapView.Layer>,
    links: MapLinks,
    onChoose: (MapView.Layer, Int) -> Unit,
    onClose: () -> Unit,
) {
    // At half height, Back would first make a list smaller that the user has scrolled.
    ModalBottomSheet(onClose, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        LazyColumn(Modifier.fillMaxSize().padding(horizontal = Spacing.medium)) {
            for (layer in layers) {
                item {
                    Text(
                        stringResource(R.string.layer_rows, layer.title, layer.count),
                        Modifier.padding(vertical = Spacing.small).semantics { heading() },
                        style = MaterialTheme.typography.titleSmall,
                    )
                }
                items(layer.count) { index ->
                    val row = remember(layer, index) { layer.row(index) }
                    val hasMore = row.fields.isNotEmpty() || layer.link(index)?.let(links.canOpen) == true
                    RowItem(row, onDetails = { onChoose(layer, index) }.takeIf { hasMore })
                    HorizontalDivider()
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RowSheet(
    chosen: PanelRow,
    links: MapLinks,
    onOpenLink: (MapLink, title: String) -> Unit,
    onClose: () -> Unit,
) = ModalBottomSheet(onClose) {
    val row = chosen.row
    Column(
        Modifier.verticalScroll(rememberScrollState()).fillMaxWidth().padding(Spacing.medium),
        verticalArrangement = Arrangement.spacedBy(Spacing.small),
    ) {
        Text(row.title, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleMedium)
        Fields(row)
        chosen.link?.takeIf(links.canOpen)?.let { link ->
            TextButton(
                {
                    onClose()
                    onOpenLink(link, row.title)
                },
            ) { Text(link.label) }
        }
    }
}

private fun mapPalette(palette: Palette, isDark: Boolean) = MapPalette(
    isDark = isDark,
    ok = hex(palette.status(Status.OK).foreground),
    warning = hex(palette.status(Status.WARNING).foreground),
    critical = hex(palette.status(Status.CRITICAL).foreground),
    unknown = hex(palette.status(Status.UNKNOWN).foreground),
    brand = hex(palette.brand),
    onBrand = hex(palette.onBrand),
    ink = hex(palette.ink),
    muted = hex(palette.muted),
    surface = hex(palette.surface),
    land = hex(palette.map.land),
    border = hex(palette.map.border),
    sea = hex(palette.map.sea),
)

/** The colour as `#rrggbb`. */
@OptIn(ExperimentalStdlibApi::class)
private fun hex(color: Color): String = "#" + color.toArgb().toHexString().takeLast(6)
