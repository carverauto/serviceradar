package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.RecordScreen
import com.serviceradar.mobile.appmodel.screens.TraceScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RecordView
import com.serviceradar.mobile.explore.SnoozeTime
import com.serviceradar.mobile.explore.TraceView
import com.serviceradar.mobile.panels.DetailsDialog
import com.serviceradar.mobile.panels.RowItem
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.ConfirmDialog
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
        item { RowItem(view.summary, onDetails = null, inset = Spacing.medium) }
        item { FieldList(view.fields) }
        item { RecordLinks(view, place) }
    }
}

@Composable
private fun RecordLinks(view: RecordView, place: Place) = Section(title = null) {
    view.traceId?.takeIf { place.areas.canOpen(ExploreList.TRACES) }?.let { id ->
        LinkButton(stringResource(R.string.open_trace)) { place.screens.openTrace(place.tab, id, at = view.time) }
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
            item { RowItem(summary, onDetails = null, inset = Spacing.medium) }
            item { FieldList(summary.fields) }
        }
        view.note?.let { item { Note(it) } }
        items(view.spans) { span ->
            HorizontalDivider()
            RowItem(span, onDetails = { screen.details.open(span) }, inset = Spacing.medium)
        }
        item {
            Section(title = null) {
                if (place.areas.canOpen(ExploreList.LOGS)) {
                    LinkButton(stringResource(R.string.trace_logs)) {
                        place.screens.openList(place.tab, ExploreList.LOGS, screen.logs(Instant.now()))
                    }
                }
                BrowserButton(TraceView.page(screen.id), place)
            }
        }
    }
    details?.let { DetailsDialog(it, onClose = screen.details::close) }
}

@Composable
fun AlertContent(screen: AlertScreen, place: Place, modifier: Modifier = Modifier) {
    val state by screen.alert.state.collectAsState()
    if (state == PartState.Empty) return TabText(place.describe(ApiException.NotFound()), modifier)
    val formats = rememberFormats()
    val result by screen.result.collectAsState()
    DetailPage(screen.alert::refresh, modifier) {
        item {
            PartContent(screen.alert, place.describe, empty = null) { alert ->
                val now = Instant.now()
                val view = remember(alert, formats) { alert.details(formats, now) }
                Section(title = null) {
                    RowItem(view.summary, onDetails = null, inset = Spacing.medium)
                    result?.let {
                        // The user must hear it too.
                        val spoken = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                        Text(it.message(place.installation, formats), spoken.padding(horizontal = Spacing.medium))
                    }
                    if (place.areas.canChangeAlerts) AlertButtons(screen.id, alert, place)
                    FieldList(view.fields)
                    RecordLinks(view, place)
                }
            }
        }
    }
}

/** They wait for the answer to the last one. */
@Composable
private fun AlertButtons(id: String, alert: Alert, place: Place) {
    val changing by place.screens.changingAlerts.collectAsState()
    val isEnabled = id !in changing
    var isResolving by rememberSaveable { mutableStateOf(false) }

    fun send(action: AlertAction) = place.screens.changeAlert(id, alert.title, action)

    FlowRow(
        Modifier.padding(horizontal = Spacing.medium),
        horizontalArrangement = Arrangement.spacedBy(Spacing.small),
        verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
    ) {
        for (kind in alert.actions(Instant.now())) {
            key(kind) {
                when (kind) {
                    AlertAction.Kind.ACKNOWLEDGE -> ActionButton(kind, isEnabled) { send(AlertAction.Acknowledge) }
                    AlertAction.Kind.SNOOZE -> SnoozeButton(isEnabled) { send(AlertAction.Snooze(it)) }
                    AlertAction.Kind.UNSNOOZE -> ActionButton(kind, isEnabled) { send(AlertAction.Unsnooze) }
                    AlertAction.Kind.RESOLVE -> ActionButton(kind, isEnabled) { isResolving = true }
                }
            }
        }
    }
    if (isResolving) {
        ConfirmDialog(
            stringResource(R.string.resolve_title),
            stringResource(R.string.resolve_message),
            stringResource(R.string.resolve),
            onConfirm = { send(AlertAction.Resolve) },
            onClose = { isResolving = false },
        )
    }
}

@Composable
private fun ActionButton(kind: AlertAction.Kind, isEnabled: Boolean, onClick: () -> Unit) =
    OutlinedButton(onClick, enabled = isEnabled) { Text(kind.label) }

@Composable
private fun SnoozeButton(isEnabled: Boolean, onChoose: (SnoozeTime) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        ActionButton(AlertAction.Kind.SNOOZE, isEnabled) { isOpen = true }
        DropdownMenu(isOpen, onDismissRequest = { isOpen = false }) {
            for (time in SnoozeTime.entries) {
                DropdownMenuItem(
                    text = { Text(time.label) },
                    onClick = {
                        isOpen = false
                        onChoose(time)
                    },
                )
            }
        }
    }
}
