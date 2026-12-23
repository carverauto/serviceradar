package com.serviceradar.mobile.video

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridScope
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraQuery
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.RowPages
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.observe.GroupChip
import com.serviceradar.mobile.observe.Note
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.observe.SearchField
import com.serviceradar.mobile.panels.StatusMark
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.rememberFormats

/** In its usual size, text needs so much for a name and a state. Larger text gets wider tiles. */
private val TILE_WIDTH = 160.dp

/** The cameras with their stills. [chosen] is the ID of the one that is open next to the list. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CameraListContent(screen: CameraListScreen, place: Place, chosen: String?, modifier: Modifier = Modifier) {
    val state by screen.rows.state.collectAsState()
    val stills by screen.stills.collectAsState()
    val formats = rememberFormats()
    val view = remember(state) {
        RowsView.of(state, CameraQuery.EMPTY_TEXT, place.describe) { row, _ -> Camera.listed(row) }
    }
    val grid = rememberLazyGridState()
    LaunchedEffect(screen, grid) {
        // Only the tiles have a text as their key.
        snapshotFlow { grid.layoutInfo.visibleItemsInfo.mapNotNull { it.key as? String } }.collect(screen::see)
    }

    fun open(camera: Camera) {
        if (camera.id == chosen) return
        // It takes the place of the one that is open.
        if (chosen != null) place.screens.back(place.tab)
        place.screens.openCamera(place.tab, camera)
    }

    fun LazyGridScope.line(content: @Composable () -> Unit) = item(span = { GridItemSpan(maxLineSpan) }) { content() }

    val failure: @Composable () -> Unit = {
        view.failure?.let { Notice(it, screen.rows::retry, Modifier.padding(top = Spacing.small)) }
    }
    Column(modifier.fillMaxSize()) {
        // It stays in sight, because the user is at the end of the tiles when the next page fails.
        if (view.rows.isNotEmpty()) failure()
        PullToRefreshBox(view.isRefreshing, screen.rows::refresh, Modifier.fillMaxSize()) {
            LazyVerticalGrid(
                GridCells.Adaptive(TILE_WIDTH * LocalDensity.current.fontScale),
                Modifier.fillMaxSize(),
                grid,
                contentPadding = PaddingValues(bottom = Spacing.medium),
            ) {
                line { Filters(screen) }
                RowPages.age(state.pages, refreshes = true, formats)?.let { line { Note(it) } }
                if (view.rows.isEmpty()) line { failure() }
                if (view.isLoading) line { CenteredProgress() }
                view.empty?.let { line { TabText(it) } }
                itemsIndexed(view.rows, key = { index, row -> row.key ?: index }) { _, row ->
                    // Without the permission it is the same for every camera, also for one the list has not asked for.
                    val still =
                        stills[row.key] ?: stills.values.firstOrNull().takeIf { place.areas.cameras.live == null }
                    val camera = remember(row) { Camera.of(row.source) }
                    Tile(row.row, still, isChosen = chosen != null && row.key == chosen) { camera?.let(::open) }
                }
                if (view.hasMore) {
                    line {
                        LaunchedEffect(state.pages) { screen.rows.loadMore() }
                        CenteredProgress()
                    }
                }
            }
        }
    }
}

@Composable
private fun Filters(screen: CameraListScreen) = Column(
    Modifier.padding(horizontal = Spacing.medium),
    verticalArrangement = Arrangement.spacedBy(Spacing.small),
) {
    val state by screen.state.collectAsState()
    val vendors by screen.vendors.collectAsState()
    SearchField(
        stringResource(R.string.camera_search),
        state.typed,
        { screen.state.value.typed },
        onSearch = screen::search,
    )
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(Spacing.small),
        verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
    ) {
        for (group in listOf(CameraQuery.AVAILABILITY, CameraQuery.vendors(vendors))) {
            if (group.choices.isEmpty()) continue
            GroupChip(group, state.query.choices[group.title]) { screen.choose(group, it) }
        }
    }
}

@Composable
private fun Tile(row: RowView, still: Still?, isChosen: Boolean, onOpen: () -> Unit) {
    val palette = LocalPalette.current
    val shape = RoundedCornerShape(Radius.surface)
    Surface(
        Modifier
            .padding(Spacing.small)
            .clip(shape)
            .clickable(onClick = onOpen)
            .semantics { if (isChosen) selected = true },
        shape = shape,
        color = if (isChosen) palette.selected else palette.surface,
        border = BorderStroke(1.dp, if (isChosen) palette.brand else palette.line),
    ) {
        Column {
            Box(Modifier.fillMaxWidth().aspectRatio(PICTURE_SHAPE)) {
                StillPicture(still, description = null, scale = ContentScale.Crop)
            }
            Column(Modifier.padding(Spacing.small), verticalArrangement = Arrangement.spacedBy(Spacing.xsmall)) {
                Text(row.title, style = MaterialTheme.typography.labelLarge)
                row.status?.let { StatusMark(it.status, row.value ?: it.status.word) }
                row.detail?.let { Text(it, color = palette.muted, style = MaterialTheme.typography.bodySmall) }
                StillTime(still)
            }
        }
    }
}

/** Nothing without a picture. */
@Composable
internal fun StillTime(still: Still?, modifier: Modifier = Modifier) {
    if (still !is Still.Picture) return
    Text(
        stringResource(R.string.picture_from, rememberFormats().dateTime(still.capturedAt)),
        modifier,
        color = LocalPalette.current.muted,
        style = MaterialTheme.typography.bodySmall,
    )
}
