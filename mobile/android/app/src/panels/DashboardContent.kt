package com.serviceradar.mobile.panels

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.Details
import com.serviceradar.mobile.appmodel.screens.PanelRow
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.OpenDashboard
import com.serviceradar.mobile.dashboards.Panel
import com.serviceradar.mobile.dashboards.PanelLayout
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.tabletGrid
import com.serviceradar.mobile.dashboards.view.PanelView
import com.serviceradar.mobile.dashboards.view.gridLines
import com.serviceradar.mobile.dashboards.view.rows
import com.serviceradar.mobile.dashboards.view.showsGrid
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.rememberFormats

private val GRID_ROW = 56.dp

/** A dashboard, or why it is not here. [describe] tells the user why a request failed. */
@Composable
fun DashboardContent(
    screen: DashboardScreen,
    describe: (ApiException) -> String,
    onOpenPage: (WebPath) -> Unit,
    links: MapLinks,
    modifier: Modifier = Modifier,
) {
    val state by screen.state.collectAsState()
    val open = state.open
    val failure = state.failure
    when {
        open != null -> key(open) {
            Panels(open, state.fullDashboard, screen.details, describe, onOpenPage, links, modifier)
        }

        failure != null -> Column(modifier.verticalScroll(rememberScrollState())) {
            TabText(describe(failure))
            TextButton(screen::load, Modifier.padding(horizontal = Spacing.medium)) {
                Text(stringResource(R.string.try_again))
            }
            state.fullDashboard?.let {
                FullDashboardButton(it, onOpenPage, Modifier.padding(horizontal = Spacing.medium))
            }
        }

        else -> CenteredProgress(modifier)
    }
}

@Composable
private fun FullDashboardButton(page: WebPath, onOpenPage: (WebPath) -> Unit, modifier: Modifier = Modifier) =
    TextButton({ onOpenPage(page) }, modifier) { Text(stringResource(R.string.open_full_dashboard)) }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Panels(
    open: OpenDashboard,
    fullDashboard: WebPath?,
    details: Details<PanelRow>,
    describe: (ApiException) -> String,
    onOpenPage: (WebPath) -> Unit,
    links: MapLinks,
    modifier: Modifier,
) {
    val state by open.state.collectAsState()
    val openRow by details.state.collectAsState()
    val dashboard = open.dashboard
    val formats = rememberFormats()

    @Composable
    fun Card(panel: Panel, modifier: Modifier, isInGrid: Boolean) {
        val shown = state.panels.getValue(panel.id)
        val chosen = openRow?.takeIf { it.panelId == panel.id }
        PanelCard(
            panel.title,
            remember(shown, formats) { PanelView.of(shown, formats, describe) },
            chosen?.row,
            onDetails = { if (it == null) details.close() else details.open(PanelRow(panel.id, it)) },
            onRetry = { open.reload(panel.id) },
            onOpenInBrowser = dashboard.webPath?.let { page -> { onOpenPage(page) } },
            modifier,
        ) { body ->
            val height = if (isInGrid) Modifier.weight(1f) else Modifier
            MapPanel(
                body.map,
                dashboard.basemap,
                links,
                chosen,
                onChoose = { layer, index ->
                    details.open(PanelRow(panel.id, layer.row(index), layer.link(index)))
                },
                onClose = details::close,
                fillsHeight = isInGrid,
                height,
            )
        }
    }

    @Composable
    fun Header() = Column(verticalArrangement = Arrangement.spacedBy(Spacing.small)) {
        dashboard.description?.ifBlank { null }?.let { Text(it, color = LocalPalette.current.muted) }
        fullDashboard?.let { FullDashboardButton(it, onOpenPage) }
        DashboardInputs(open, state.inputs)
        if (dashboard.panels.isEmpty()) Text(stringResource(R.string.no_panels))
    }

    // Each panel shows its own progress, so the pull has none.
    PullToRefreshBox(isRefreshing = false, onRefresh = open::reload, modifier.fillMaxSize()) {
        BoxWithConstraints {
            val textScale = LocalDensity.current.fontScale
            if (showsGrid(maxWidth.value, textScale)) {
                val panels = remember(dashboard) { dashboard.panels.tabletGrid() }
                Column(
                    Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(Spacing.medium),
                    verticalArrangement = Arrangement.spacedBy(Spacing.medium),
                ) {
                    Header()
                    PanelGrid(panels.map { it.layout }) {
                        for (panel in panels) key(panel.id) { Card(panel, Modifier, isInGrid = true) }
                    }
                }
            } else {
                val rows = remember(dashboard, textScale) { dashboard.panels.rows(textScale) }
                LazyColumn(
                    Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(Spacing.medium),
                    verticalArrangement = Arrangement.spacedBy(Spacing.medium),
                ) {
                    item { Header() }
                    // What a panel keeps, such as whether all its rows show, stays with it when the rows change.
                    items(rows, key = { row -> row.first().id }) { row ->
                        Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(Spacing.medium)) {
                            for (panel in row) key(panel.id) { Card(panel, Modifier.weight(1f), isInGrid = false) }
                        }
                    }
                }
            }
        }
    }
}

/** Places each child of [content] at its layout. A row grows when the text in it needs more room. */
@Composable
private fun PanelGrid(layouts: List<PanelLayout>, content: @Composable () -> Unit) =
    Layout(content, Modifier.fillMaxWidth()) { panels, constraints ->
        val gap = Spacing.medium.roundToPx()
        val column = (constraints.maxWidth + gap) / PanelLayout.COLUMNS
        val widths = layouts.map { it.width * column - gap }
        val needed = panels.mapIndexed { index, panel -> panel.minIntrinsicHeight(widths[index]) + gap }
        val lines = gridLines(layouts, needed, GRID_ROW.roundToPx())
        val placed =
            panels.mapIndexed { index, panel ->
                val (_, y, _, rows) = layouts[index]
                panel.measure(Constraints.fixed(widths[index], lines[y + rows] - lines[y] - gap))
            }
        layout(constraints.maxWidth, lines.last()) {
            placed.forEachIndexed { index, panel ->
                panel.placeRelative(layouts[index].x * column, lines[layouts[index].y])
            }
        }
    }
