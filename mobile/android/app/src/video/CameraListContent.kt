package com.serviceradar.mobile.video

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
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
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.RowPage
import com.serviceradar.mobile.explore.RowPages
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.observe.GroupChip
import com.serviceradar.mobile.observe.Note
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.observe.SearchField
import com.serviceradar.mobile.panels.StatusMark
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.rememberFormats

/** In its usual size, text needs so much for a name and a state. Larger text gets wider tiles. */
private val TILE_WIDTH = 160.dp
private val BETWEEN_PICTURES = 3.dp

/** What the list shows, without its stills. */
@Composable
internal fun cameraRows(state: PagedState<RowPage>, place: Place): RowsView = remember(state) {
    RowsView.of(state, CameraQuery.EMPTY_TEXT, place.describe) { row, _ -> Camera.listed(row) }
}

/**
 * The cameras with their stills. [chosen] is the ID of the one that is open next to the list. [top] stands above them
 * in place of the search field and the filters.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CameraListContent(
    screen: CameraListScreen,
    place: Place,
    chosen: String?,
    modifier: Modifier = Modifier,
    top: (@Composable () -> Unit)? = null,
) {
    val state by screen.rows.state.collectAsState()
    val stills by screen.stills.collectAsState()
    val formats = rememberFormats()
    val view = cameraRows(state, place)

    fun open(camera: Camera) {
        if (camera.id == chosen) return
        // It takes the place of the one that is open.
        if (chosen != null) place.screens.back(place.tab)
        place.screens.openCamera(place.tab, camera)
    }

    val failure: @Composable () -> Unit = {
        view.failure?.let { Notice(it, screen.rows::retry, Modifier.padding(top = Spacing.small)) }
    }
    Column(modifier.fillMaxSize()) {
        // It stays in sight, because the user is at the end of the tiles when the next page fails.
        if (view.rows.isNotEmpty()) failure()
        PullToRefreshBox(view.isRefreshing, screen.rows::refresh, Modifier.fillMaxSize()) {
            TileList(
                view.rows,
                screen::see,
                top = {
                    item { if (top == null) Filters(screen) else top() }
                    RowPages.age(state.pages, refreshes = true, formats)?.let { item { Note(it) } }
                    if (view.rows.isEmpty()) item { failure() }
                    if (view.isLoading) item { CenteredProgress() }
                    view.empty?.let { item { TabText(it) } }
                },
                tile = { row, isFirst, tile ->
                    // Without the permission it is the same for every camera, also for one the list has not asked for.
                    val still =
                        stills[row.key] ?: stills.values.firstOrNull().takeIf { place.areas.cameras.live == null }
                    val camera = remember(row) { Camera.of(row.source) }
                    Tile(
                        row.row,
                        still,
                        captionOf(still),
                        isChosen = chosen != null && row.key == chosen,
                        isFirst,
                        tile,
                    ) {
                        camera?.let(::open)
                    }
                },
            ) {
                if (view.hasMore) {
                    item {
                        LaunchedEffect(state.pages) { screen.rows.loadMore() }
                        CenteredProgress()
                    }
                }
            }
        }
    }
}

/**
 * As many tiles in a line as there is room for, all of them as high as the highest one, which a lazy grid cannot do.
 * [top] comes above them and [bottom] below. [onSee] gets the keys of the rows whose tiles are in sight.
 */
@Composable
private fun TileList(
    rows: List<ExploreRow>,
    onSee: (List<String>) -> Unit,
    top: LazyListScope.() -> Unit,
    tile: @Composable (ExploreRow, isFirst: Boolean, Modifier) -> Unit,
    bottom: LazyListScope.() -> Unit,
) = BoxWithConstraints(Modifier.fillMaxSize()) {
    val columns = maxOf(1, (maxWidth / (TILE_WIDTH * LocalDensity.current.fontScale)).toInt())
    val lines = remember(rows, columns) { rows.chunked(columns) }
    val list = rememberLazyListState()
    LaunchedEffect(list, lines, onSee) {
        snapshotFlow {
            val seen = list.layoutInfo.visibleItemsInfo.mapTo(mutableSetOf<Any?>()) { it.key }
            lines.filter { it.first().key in seen }.flatten().mapNotNull { it.key }
        }.collect { onSee(it) }
    }
    LazyColumn(Modifier.fillMaxSize(), list, contentPadding = PaddingValues(bottom = Spacing.medium)) {
        top()
        itemsIndexed(lines, key = { index, line -> line.first().key ?: index }) { _, line ->
            Row(Modifier.height(IntrinsicSize.Min), Arrangement.spacedBy(BETWEEN_PICTURES)) {
                line.forEachIndexed { index, row ->
                    key(row.key) { tile(row, index == 0, Modifier.weight(1f).fillMaxHeight()) }
                }
                repeat(columns - line.size) { Spacer(Modifier.weight(1f)) }
            }
        }
        bottom()
    }
}

@Composable
private fun Filters(screen: CameraListScreen) = Column(
    Modifier.padding(horizontal = LocalPageSide.current).padding(bottom = 12.dp),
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
private fun Tile(
    row: RowView,
    still: Still?,
    caption: String?,
    isChosen: Boolean,
    isFirst: Boolean,
    modifier: Modifier,
    onOpen: () -> Unit,
) {
    val palette = LocalPalette.current
    Column(
        modifier
            .background(if (isChosen) palette.selected else palette.canvas)
            .clickable(onClick = onOpen)
            .semantics { if (isChosen) selected = true },
    ) {
        Box(Modifier.fillMaxWidth().aspectRatio(PICTURE_SHAPE)) {
            StillPicture(still, description = null, scale = ContentScale.Crop)
        }
        // The words of the first one stand below the title of the page.
        Column(
            Modifier.padding(start = if (isFirst) LocalPageSide.current else 12.dp, end = Spacing.small)
                .padding(top = 10.dp, bottom = Spacing.medium),
            Arrangement.spacedBy(2.dp),
        ) {
            Text(row.title, color = palette.ink, style = TypeScale.heading)
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(Spacing.small),
                itemVerticalAlignment = Alignment.CenterVertically,
            ) {
                row.status?.let { StatusMark(it.status, row.value ?: it.status.word) }
                row.detail?.let { Text(it, color = palette.muted, style = TypeScale.caption) }
            }
            caption?.let { StillCaption(it) }
        }
    }
}
