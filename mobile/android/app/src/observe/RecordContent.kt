package com.serviceradar.mobile.observe

import androidx.compose.foundation.lazy.items
import androidx.compose.material3.HorizontalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.RecordScreen
import com.serviceradar.mobile.appmodel.screens.TraceScreen
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RecordView
import com.serviceradar.mobile.explore.TraceQueries
import com.serviceradar.mobile.explore.TraceView
import com.serviceradar.mobile.panels.DetailsDialog
import com.serviceradar.mobile.panels.RowItem
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** A log, an event, a metric or a flow. */
@Composable
fun RecordContent(screen: RecordScreen, place: Place, modifier: Modifier = Modifier) {
    val formats = rememberFormats()
    val view = remember(screen, formats) { RecordView.of(screen.list, screen.row, formats, Instant.now()) }
    DetailPage(onRefresh = null, modifier) {
        item { RowItem(view.summary, onDetails = null, inset = LocalPageSide.current) }
        item { FieldList(view.fields) }
        item { RecordLinks(view, place) }
    }
}

@Composable
private fun RecordLinks(view: RecordView, place: Place) = Section(title = null) {
    view.traceId?.takeIf { place.areas.canOpen(ExploreList.TRACES) }?.let { id ->
        LinkButton(stringResource(R.string.open_trace)) { place.screens.openTrace(place.tab, id) }
    }
    view.deviceUid?.takeIf { place.areas.canOpen(ExploreList.DEVICES) }?.let { uid ->
        LinkButton(stringResource(R.string.open_device)) { place.screens.openDevice(place.tab, uid, title = "") }
    }
    BrowserButton(view.page, place)
}

/** A trace and its spans in the order they started. */
@Composable
fun TraceContent(screen: TraceScreen, place: Place, modifier: Modifier = Modifier) {
    val state by screen.trace.state.collectAsState()
    val formats = rememberFormats()
    val details by screen.details.state.collectAsState()
    val shown = state as? PartState.Shown
    val view = remember(shown?.value, formats) {
        shown?.value?.let { TraceView.of(it.summary, it.spans, formats, Instant.now()) }
    }
    DetailPage(screen.trace::refresh, modifier) {
        when (val now = state) {
            PartState.Loading -> item { CenteredProgress() }
            PartState.Empty -> item { TabText(stringResource(R.string.trace_missing)) }
            is PartState.Failed -> item { Notice(place.describe(now.error), screen.trace::refresh) }
            is PartState.Shown -> now.failure?.let { item { Notice(place.describe(it), screen.trace::refresh) } }
        }
        if (view == null) return@DetailPage
        view.summary?.let { summary ->
            item { RowItem(summary, onDetails = null, inset = LocalPageSide.current) }
            item { FieldList(summary.fields) }
        }
        view.note?.let { item { Note(it) } }
        items(view.spans) { span ->
            HorizontalDivider()
            RowItem(span, onDetails = { screen.details.open(span) }, inset = LocalPageSide.current)
        }
        item {
            Section(title = null) {
                if (place.areas.canOpen(ExploreList.LOGS)) {
                    LinkButton(stringResource(R.string.trace_logs)) {
                        place.screens.openList(place.tab, ExploreList.LOGS, TraceQueries.logs(screen.id))
                    }
                }
                BrowserButton(TraceView.page(screen.id), place)
            }
        }
    }
    details?.let { DetailsDialog(it, onClose = screen.details::close) }
}
