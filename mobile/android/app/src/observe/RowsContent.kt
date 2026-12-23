package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.InterfacesScreen
import com.serviceradar.mobile.appmodel.screens.ResultScreen
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.ResultView
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.RowPages
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.panels.DetailsDialog
import com.serviceradar.mobile.panels.LineChartView
import com.serviceradar.mobile.panels.RowItem
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** The interfaces of a device, page by page. */
@Composable
fun InterfacesContent(screen: InterfacesScreen, place: Place, modifier: Modifier = Modifier) = RowsContent(
    screen.rows,
    read = { row, _ -> InterfaceView.row(row) },
    empty = stringResource(R.string.no_interfaces),
    place,
    modifier,
    refreshes = true,
    onOpen = { place.screens.openInterface(place.tab, screen.uid, it.source) },
)

/** The answer to a query that no list can show. */
@Composable
fun ResultContent(screen: ResultScreen, place: Place, modifier: Modifier = Modifier) {
    val state by screen.rows.state.collectAsState()
    val formats = rememberFormats()
    val columns = state.pages.firstOrNull()?.result?.columns.orEmpty()
    val chart = remember(state.pages, formats) {
        ResultView.chart(screen.text, state.pages.flatMap { it.result.rows }, formats)
    }
    val details by screen.details.state.collectAsState()
    RowsContent(
        screen.rows,
        read = { row, _ -> ExploreRow(key = null, row) { ResultView.row(columns, row, formats) } },
        empty = stringResource(R.string.no_rows),
        place,
        modifier,
        onEditQuery = { place.screens.openEditor(place.tab, screen.text) },
        onOpen = { screen.details.open(it.row) },
    ) {
        item { QueryLine(screen.text) { place.screens.openEditor(place.tab, screen.text) } }
        RowList.note(screen.text, state.pages)?.let { item { Note(it) } }
        chart?.let { item { LineChartView(it, Modifier.padding(LocalPageSide.current, Spacing.medium)) } }
    }
    details?.let { DetailsDialog(it, onClose = screen.details::close) }
}

/**
 * The rows of [list] with the next page at the end, below the [header]. [empty] is what to say when there
 * are none. [refreshes] tells whether the screen keeps the list fresh. [onEditQuery] is null for a query that
 * the user did not write.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RowsContent(
    list: RowList,
    read: (SrqlRow, Instant) -> ExploreRow,
    empty: String,
    place: Place,
    modifier: Modifier = Modifier,
    refreshes: Boolean = false,
    onEditQuery: (() -> Unit)? = null,
    onOpen: (ExploreRow) -> Unit,
    header: LazyListScope.() -> Unit = {},
) {
    val state by list.state.collectAsState()
    val formats = rememberFormats()
    val view = remember(state, formats, empty) { RowsView.of(state, empty, place.describe, read) }
    val failure: @Composable () -> Unit = {
        view.failure?.let { Notice(it, list::retry.takeIf { view.canRetry }, Modifier.padding(top = Spacing.small)) }
        if (view.isRefused && onEditQuery != null) {
            TextButton(onEditQuery, Modifier.padding(horizontal = LocalPageSide.current - 12.dp)) {
                Text(stringResource(R.string.edit_query))
            }
        }
    }
    Column(modifier.fillMaxSize()) {
        // It stays in sight, because the user is at the end of the rows when the next page fails.
        if (view.rows.isNotEmpty()) failure()
        PullToRefreshBox(view.isRefreshing, list::refresh, Modifier.fillMaxSize()) {
            LazyColumn(Modifier.fillMaxSize()) {
                header()
                RowPages.age(state.pages, refreshes, formats)?.let { item { Note(it) } }
                view.note?.let { item { Note(it) } }
                if (view.rows.isEmpty()) item { failure() }
                if (view.isLoading) item { CenteredProgress() }
                view.empty?.let { item { TabText(it) } }
                itemsIndexed(view.rows, key = { index, row -> row.key ?: index }) { _, row ->
                    RowItem(row.row, onDetails = { onOpen(row) }, inset = LocalPageSide.current, isShort = true)
                    HorizontalDivider()
                }
                if (view.hasMore) {
                    item {
                        LaunchedEffect(state.pages) { list.loadMore() }
                        CenteredProgress()
                    }
                }
            }
        }
    }
}

/** A sentence about the rows below. */
@Composable
internal fun Note(text: String) = Text(
    text,
    Modifier.padding(horizontal = LocalPageSide.current, vertical = Spacing.small),
    color = LocalPalette.current.muted,
    style = MaterialTheme.typography.bodySmall,
)
