package com.serviceradar.mobile.video

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraQuery
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.RowPages
import com.serviceradar.mobile.explore.Stale
import com.serviceradar.mobile.explore.state.numberOf
import com.serviceradar.mobile.observe.GroupChip
import com.serviceradar.mobile.observe.Note
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.observe.SearchField
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.state.PageLink
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.state.RefreshBox
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.ListTop
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.OpenFirst
import com.serviceradar.mobile.ui.SearchToggle
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.isLargeText
import com.serviceradar.mobile.ui.rememberFormats

/** So many cameras that are not online stand before the pictures. A few more make no difference. */
private const val FEW_NOT_ONLINE = 4
private const val A_FEW_MORE = 2

/** In its usual size, text needs so much for a name and a state. Larger text gets wider tiles. */
private val TILE_WIDTH = 160.dp
private val BETWEEN_PICTURES = 3.dp

/** The cameras with their stills. Those that are not online come first. [chosen] is the one next to the list. */
@Composable
fun CameraListContent(
    screen: CameraListScreen,
    place: Place,
    frame: Frame,
    opened: Screen?,
    modifier: Modifier = Modifier,
) {
    val state by screen.state.collectAsState()
    val list = rememberLazyListState()
    var isSearching by rememberSaveable { mutableStateOf(false) }
    val hasFilters = isSearching || !state.query.isPlain
    val rows by screen.rows.state.collectAsState()
    val start by screen.start.collectAsState()
    val isEmpty = start == null && rows.pages.isNotEmpty() && rows.pages.all { it.result.rows.isEmpty() }
    Column(modifier.fillMaxSize().statusBarsPadding()) {
        ListTop(stringResource(R.string.cameras), frame.account) {
            // Nobody looks for a camera where there is none.
            if (hasFilters || !isEmpty) {
                SearchToggle(hasFilters) {
                    isSearching = it
                    if (it) list.requestScrollToItem(0) else screen.showAll()
                }
            }
        }
        CameraTiles(screen, screen, place, frame, opened, isHome = false, list) { sentence ->
            if (hasFilters) Filters(screen)
            sentence?.let { PageText(it, Modifier.padding(bottom = 12.dp)) }
        }
    }
}

/**
 * The stills of [cameras] on the [page]. [top] stands above them and gets how many cameras are not online. The first one
 * opens by itself beside the list, and on [isHome] all pictures have one size.
 */
@Composable
internal fun CameraTiles(
    page: Screen,
    cameras: CameraListScreen,
    place: Place,
    frame: Frame,
    opened: Screen?,
    isHome: Boolean,
    list: LazyListState = rememberLazyListState(),
    top: @Composable (sentence: String?) -> Unit,
) {
    val state by cameras.rows.state.collectAsState()
    val start by cameras.start.collectAsState()
    val isAsking by cameras.isAsking.collectAsState()
    val query by cameras.state.collectAsState()
    val stills by cameras.stills.collectAsState()
    val formats = rememberFormats()
    val view = remember(state, start, isAsking, query) {
        cameras.view(state, start, isAsking, place.installation, place.describe)
    }
    val rows = view.rows
    val chosen = (opened as? CameraScreen)?.camera?.id

    fun open(row: ExploreRow) {
        val camera = Camera.of(row.source) ?: return
        if (camera.id != chosen) place.openAfter(page) { place.screens.openCamera(place.tab, camera) }
    }

    if (!isHome) OpenFirst(frame, opened, view.first?.let { { open(it) } })
    val old by cameras.stale.collectAsState()
    val now = frame.now
    val stale = Stale.of(old, state)?.text(place.describe, formats, now)
    val isLarge = isLargeText()
    var showsAll by rememberSaveable { mutableStateOf(false) }
    val notOnline = start?.tally?.notOnline ?: view.faults
    val isFolded = view.faults > FEW_NOT_ONLINE + A_FEW_MORE && !showsAll
    val others = rows.rows.drop(view.faults)
    val largest = others.firstOrNull { it.row.status?.status == Status.OK }.takeIf { !isHome && query.query.isPlain }
    RefreshBox(rows.isRefreshing, cameras::refresh, Modifier.fillMaxSize(), hasStatusBar = false) {
        TileList(
            list,
            CameraRows(
                rows.rows.take(if (isFolded) FEW_NOT_ONLINE else view.faults),
                // The largest text has no room beside a picture.
                if (isLarge) TileShape.LARGE else TileShape.ROW,
                largest,
                others.filter { it != largest },
            ),
            cameras::see,
            top = {
                item(key = "top") { Column { top(view.sentence) } }
                val failure = stale ?: rows.failure
                failure?.let {
                    item(key = "failure") { Notice(it, cameras::retry, Modifier.padding(bottom = Spacing.small)) }
                }
                if (failure == null) {
                    RowPages.oldAge(state.pages, formats, now)?.let { item(key = "age") { Note(it) } }
                }
                if (rows.isLoading && rows.rows.isEmpty()) item(key = "loading") { CenteredProgress() }
                rows.empty?.let { item(key = "empty") { TabText(it) } }
            },
            between = {
                if (isFolded) {
                    PageLink(stringResource(R.string.all_not_online, numberOf(notOnline)), { showsAll = true })
                } else {
                    view.moreNotOnline?.let { PageLink(it, cameras::showNotOnline) }
                }
                start?.tally?.online?.takeIf { view.faults > 0 && others.isNotEmpty() }?.let {
                    SectionHeader(stringResource(R.string.online_count, numberOf(it)))
                }
            },
            tile = { row, shape, tile ->
                // Without the permission it is the same for every camera, also for one the list has not asked for.
                val still =
                    stills[row.key] ?: stills.values.firstOrNull().takeIf { place.areas.cameras.live == null }
                CameraTile(row, still, shape, isChosen = chosen != null && row.key == chosen, now, tile) { open(row) }
            },
        ) {
            // The next page failed at the end of the tiles, where the user is.
            if (state.lacksMore && rows.failure != null) {
                item(key = "more") { Notice(rows.failure.orEmpty(), cameras::retry) }
            } else if (rows.hasMore && rows.failure == null) {
                item(key = "more") {
                    LaunchedEffect(state.pages) { cameras.rows.loadMore() }
                    CenteredProgress()
                }
            }
        }
    }
}

/** The cameras of a list in the order in which they stand: small rows, one [largest] picture, and the others. */
private data class CameraRows(
    val notOnline: List<ExploreRow>,
    val shape: TileShape,
    val largest: ExploreRow?,
    val others: List<ExploreRow>,
)

/**
 * As many tiles in a line as there is room for, all of them as high as the highest one, which a lazy grid cannot do.
 * [top] comes above them, [between] after those that are not online, and [bottom] below. [onSee] gets the keys of the
 * rows whose tiles are in sight.
 */
@Composable
private fun TileList(
    list: LazyListState,
    cameras: CameraRows,
    onSee: (List<String>) -> Unit,
    top: LazyListScope.() -> Unit,
    between: @Composable () -> Unit,
    tile: @Composable (ExploreRow, TileShape, Modifier) -> Unit,
    bottom: LazyListScope.() -> Unit,
) = BoxWithConstraints(Modifier.fillMaxSize()) {
    val columns = maxOf(1, (maxWidth / (TILE_WIDTH * LocalDensity.current.fontScale)).toInt())
    val inRow = if (cameras.shape == TileShape.ROW && maxWidth >= TWO_ROWS) 2 else 1
    val parts = remember(cameras, columns, inRow) {
        Triple(
            cameras.notOnline.chunked(inRow),
            listOfNotNull(cameras.largest).map { listOf(it) },
            cameras.others.chunked(columns),
        )
    }
    val (notOnline, largest, others) = parts
    LaunchedEffect(list, parts, onSee) {
        snapshotFlow {
            val seen = list.layoutInfo.visibleItemsInfo.mapTo(mutableSetOf<Any?>()) { it.key }
            (notOnline + largest + others).filter { it.first().key in seen }.flatten().mapNotNull { it.key }
        }.collect { onSee(it) }
    }

    fun LazyListScope.lines(lines: List<List<ExploreRow>>, places: Int, shape: TileShape) =
        itemsIndexed(lines, key = { index, line -> line.first().key ?: "$shape $index" }) { _, line ->
            // Words beside each other share the space between them.
            val isHalf = shape == TileShape.ROW && places > 1
            val side = if (isHalf) Spacing.medium else LocalPageSide.current
            val outer = Modifier.padding(horizontal = LocalPageSide.current - side)
            CompositionLocalProvider(LocalPageSide provides side) {
                Row(outer.height(IntrinsicSize.Min), Arrangement.spacedBy(BETWEEN_PICTURES)) {
                    for (row in line) key(row.key) { tile(row, shape, Modifier.weight(1f).fillMaxHeight()) }
                    repeat(places - line.size) { Spacer(Modifier.weight(1f)) }
                }
            }
        }
    LazyColumn(Modifier.fillMaxSize(), list, contentPadding = PaddingValues(bottom = Spacing.medium)) {
        top()
        lines(notOnline, inRow, cameras.shape)
        item(key = "between") { Column { between() } }
        lines(largest, 1, TileShape.LARGE)
        lines(others, columns, TileShape.SMALL)
        bottom()
    }
}

/** Wide enough for two cameras in small rows beside each other. */
private val TWO_ROWS = 640.dp

@Composable
internal fun Filters(screen: CameraListScreen) = Column(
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
