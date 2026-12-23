package com.serviceradar.mobile.state

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.row
import com.serviceradar.mobile.explore.state.AlertAround
import com.serviceradar.mobile.explore.state.AlertPage
import com.serviceradar.mobile.explore.state.StateQueries
import com.serviceradar.mobile.explore.state.stateText
import com.serviceradar.mobile.explore.state.summary
import com.serviceradar.mobile.observe.FieldList
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.EventItem
import com.serviceradar.mobile.ui.EventList
import com.serviceradar.mobile.ui.LimitChart
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.PageRow
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.TimeScoreDrawing
import com.serviceradar.mobile.ui.drawing.EventMark
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import com.serviceradar.mobile.ui.drawing.Trouble
import java.time.Instant

/** What the server knows around an alert. A part without data has no place on the page. */
@Composable
internal fun AlertEvidence(screen: AlertScreen, alert: Alert, place: Place, formats: Formats, now: Instant) {
    val found by screen.around.collectAsState()
    val me = place.areas.state.email
    val page = remember(alert, found, formats, now) { AlertPage.of(alert, found, me, formats, now) }
    Column {
        alert.summary()?.let {
            SelectionContainer {
                Text(
                    it,
                    Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.medium),
                    color = LocalPalette.current.ink,
                    style = TypeScale.body,
                )
            }
        }
        val around = found
        if (around == null) {
            CenteredProgress()
        } else {
            around.failure?.let { Notice(place.describe(it), screen::refresh, Modifier.padding(top = Spacing.medium)) }
            Drawings(alert, around, page, formats, now)
            Neighbours(alert, around, page, place, formats, now)
            Logs(around, page, place, formats, now)
        }
        if (page.history.isNotEmpty()) {
            SectionHeader(stringResource(R.string.alert_history))
            EventList(
                page.history.mapIndexed { index, line ->
                    EventItem(
                        "$index",
                        line.time,
                        line.text,
                        detail = "",
                        alert.mark(
                            isFirst =
                                index == page.history.lastIndex,
                        ),
                    )
                },
            )
        }
        AllDetails(alert, formats, now)
    }
}

/** What is still open runs from where it began up to now. */
private fun Alert.mark(isFirst: Boolean): EventMark = when {
    !isFirst || !isOpen -> EventMark.Action
    isCritical -> EventMark.Open(Trouble.CRITICAL)
    severity == Severity.WARNING -> EventMark.Open(Trouble.WARNING)
    else -> EventMark.Action
}

@Composable
private fun Drawings(alert: Alert, around: AlertAround, page: AlertPage, formats: Formats, now: Instant) {
    val axis = around.axis ?: return
    // The axis of an alert that is over does not end now.
    val last = if (alert.isResolved) axis.end else now
    val end = if (alert.isResolved) formats.point(axis.end, now) else stringResource(R.string.now)
    val time = { at: Instant -> formats.point(at, now) }
    page.metric?.let { metric ->
        remember(metric, last) { LimitDrawing.of(metric.samples, metric.limit, last) }
            ?.let { LimitChart(it, metric::text, time, Modifier.padding(top = Spacing.medium), end) }
    }
    remember(alert, around, page.lanes) { AlertPage.score(alert, around, page.lanes) }
        ?.let { TimeScoreDrawing(it, time, Modifier.padding(top = 14.dp), formats.zone, end) }
}

/** The device, its site, and what else is open there. */
@Composable
private fun Neighbours(
    alert: Alert,
    around: AlertAround,
    page: AlertPage,
    place: Place,
    formats: Formats,
    now: Instant,
) {
    val screens = place.screens
    page.device?.let { device ->
        PageRow(
            device.title,
            { screens.openDevice(place.tab, device.uid, device.title) },
            Modifier.padding(top = Spacing.small),
            device.detail,
            R.drawable.ic_devices,
            isFault = device.isOffline,
        )
    }
    val site = around.device?.site
    page.site?.let { text ->
        val open = site?.let {
            { screens.openList(place.tab, ExploreList.DEVICES, StateQueries.offlineList(it)) }
        }
        PageRow(text, open, icon = R.drawable.ic_place, isFault = true)
    }
    if (around.others.isNotEmpty()) {
        SectionHeader(stringResource(R.string.other_open_alerts))
        for (other in around.others) {
            AlertLine(other, other.stateText(place.areas.state.email, formats, now), now) {
                it.id?.let { id -> if (id != alert.id) screens.openAlert(place.tab, id, it.title) }
            }
        }
    }
}

@Composable
private fun Logs(around: AlertAround, page: AlertPage, place: Place, formats: Formats, now: Instant) {
    val axis = around.axis ?: return
    if (page.logs.isEmpty()) return
    val screens = place.screens
    SectionHeader(stringResource(R.string.logs_at_that_time)) {
        PageLink(
            stringResource(R.string.all_lines),
            { screens.openList(place.tab, ExploreList.LOGS, StateQueries.logsList(around.logDevices, axis)) },
            isAtEnd = true,
        )
    }
    for (line in page.logs) {
        LogLine(line) { screens.openRow(place.tab, ExploreList.LOGS, ExploreList.LOGS.row(line.row, formats, now)) }
    }
}

@Composable
private fun LogLine(line: AlertPage.LogLine, onOpen: () -> Unit) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val status = when (line.severity) {
        Severity.CRITICAL -> palette.status(Status.CRITICAL)
        Severity.WARNING -> palette.status(Status.WARNING)
        else -> null
    }
    Column(
        Modifier.fillMaxWidth().clickable(onClick = onOpen).semantics(mergeDescendants = true) {}
            .padding(horizontal = side, vertical = 7.dp).startBar(status?.fill ?: palette.outline)
            .padding(start = Spacing.medium),
        Arrangement.spacedBy(3.dp),
    ) {
        FlowRow(horizontalArrangement = Arrangement.spacedBy(Spacing.small)) {
            line.at?.let {
                Text(it, color = palette.ink, fontFamily = FontFamily.Monospace, style = TypeScale.caption)
            }
            if (status != null) {
                Text(
                    line.word,
                    color = status.foreground,
                    fontWeight = FontWeight.SemiBold,
                    style = TypeScale.caption,
                )
            }
            line.source?.let {
                Text(
                    it,
                    color = palette.muted,
                    overflow = TextOverflow.MiddleEllipsis,
                    maxLines = 1,
                    style = TypeScale.caption,
                )
            }
        }
        Text(line.text, color = palette.ink, style = TypeScale.detail)
    }
}

/** A coloured bar at the front of a line. */
private fun Modifier.startBar(color: Color) = drawBehind {
    val width = 4.dp.toPx()
    val start = if (layoutDirection == LayoutDirection.Ltr) 0f else size.width - width
    drawRoundRect(color, Offset(start, 0f), Size(width, size.height), CornerRadius(Radius.bar.toPx()))
}

/** Every value that the server has for the alert. */
@Composable
private fun AllDetails(alert: Alert, formats: Formats, now: Instant) {
    var isOpen by rememberSaveable { mutableStateOf(false) }
    val fields = remember(alert, formats, now) { alert.details(formats, now).fields }
    val state = stringResource(if (isOpen) R.string.shown else R.string.hidden)
    Row(
        Modifier.padding(top = Spacing.aboveSection).fillMaxWidth()
            .clickable(role = Role.Button) { isOpen = !isOpen }
            .semantics { stateDescription = state }
            .heightIn(min = 48.dp).padding(horizontal = LocalPageSide.current),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            stringResource(R.string.all_details),
            Modifier.weight(1f),
            color = LocalPalette.current.ink,
            style = TypeScale.heading,
        )
        Icon(
            painterResource(R.drawable.ic_down),
            contentDescription = null,
            Modifier.rotate(if (isOpen) 180f else 0f),
            LocalPalette.current.brand,
        )
    }
    if (isOpen) FieldList(fields)
}
