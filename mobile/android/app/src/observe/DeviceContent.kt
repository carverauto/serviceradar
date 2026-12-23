package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.ChartPart
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.DeviceSection
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.FIRST_ROWS
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.row
import com.serviceradar.mobile.panels.LineChartView
import com.serviceradar.mobile.panels.RowItem
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.PageRow
import com.serviceradar.mobile.ui.SignMark
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.drawing.AlertSign
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

@Composable
fun DeviceContent(screen: DeviceScreen, place: Place, now: Instant, modifier: Modifier = Modifier) {
    val identity by screen.identity.state.collectAsState()
    if (identity == PartState.Empty) return TabText(place.describe(ApiException.NotFound()), modifier)
    val sections = remember(place.areas) { DeviceSection.of(place.areas) }
    DetailPage(screen::refresh, modifier) {
        item { DeviceState(screen, place, now) }
        for (section in sections) {
            item {
                when (section) {
                    DeviceSection.AVAILABILITY -> Availability(screen, place)
                    DeviceSection.ALERTS -> OpenAlerts(screen, place)
                    DeviceSection.CHARTS -> AgentCharts(screen, place)
                    DeviceSection.INTERFACES -> Interfaces(screen, place)
                    DeviceSection.CAMERAS -> Cameras(screen, place)
                    DeviceSection.LINKS -> Links(screen, place)
                }
            }
        }
        item { Details(screen, now) }
        item { BrowserButton(DeviceView.page(screen.uid), place) }
    }
}

/** Whether the device answers, before anything else. */
@Composable
private fun DeviceState(screen: DeviceScreen, place: Place, now: Instant) =
    PartContent(screen.identity, place.describe, empty = null) { row ->
        val formats = rememberFormats()
        val palette = LocalPalette.current
        val view = remember(row, formats, now) { DeviceView.of(row, formats, now) }
        val isOffline = view.state.severity == Severity.CRITICAL
        StateField(if (isOffline) FieldState.CRITICAL_EDGE else FieldState.PLAIN) {
            Row(
                Modifier.padding(horizontal = LocalPageSide.current).semantics(mergeDescendants = true) {},
                Arrangement.spacedBy(10.dp),
            ) {
                if (isOffline) SignMark(AlertSign.CRITICAL, Modifier.clearAndSetSemantics {})
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    val color = if (isOffline) palette.status(Status.CRITICAL).foreground else palette.ink
                    Text(view.sentence, color = color, style = TypeScale.section)
                    listOfNotNull(view.place, view.note).forEach {
                        Text(it, color = palette.muted, style = TypeScale.body)
                    }
                }
            }
        }
    }

/** All that is known about the device itself. */
@Composable
private fun Details(screen: DeviceScreen, now: Instant) {
    val formats = rememberFormats()
    val identity by screen.identity.state.collectAsState()
    val row = (identity as? PartState.Shown)?.value ?: return
    Section(stringResource(R.string.device_details)) {
        FieldList(remember(row, formats, now) { DeviceView.of(row, formats, now) }.fields)
    }
}

@Composable
private fun Availability(screen: DeviceScreen, place: Place) = Section(DeviceSection.AVAILABILITY.title) {
    val formats = rememberFormats()
    PartContent(screen.changes, place.describe, stringResource(R.string.no_changes)) { rows ->
        Rows(rows.map { DeviceView.change(it, formats) })
    }
}

@Composable
private fun OpenAlerts(screen: DeviceScreen, place: Place) = Section(DeviceSection.ALERTS.title) {
    val formats = rememberFormats()
    PartContent(screen.openAlerts, place.describe, stringResource(R.string.no_open_alerts)) { rows ->
        val alerts = rows.map { ExploreList.ALERTS.row(it, formats, Instant.now()) }
        Rows(alerts.map { it.row }) { place.screens.openRow(place.tab, ExploreList.ALERTS, alerts[it]) }
    }
    LinkButton(stringResource(R.string.all_alerts)) {
        place.screens.openList(place.tab, ExploreList.ALERTS, screen.queries.allAlerts())
    }
}

@Composable
private fun AgentCharts(screen: DeviceScreen, place: Place) = Section(DeviceSection.CHARTS.title) {
    val time by screen.time.collectAsState()
    Column(Modifier.padding(horizontal = LocalPageSide.current)) { TimeChoice(time, screen::choose) }
    val states = screen.charts.values.map { it.rows.state.collectAsState().value }
    // One sentence for all, because a device without an agent has none of them.
    if (states.all { it == PartState.Empty }) {
        return@Section Text(
            stringResource(R.string.no_agent_metrics),
            Modifier.padding(horizontal = LocalPageSide.current),
        )
    }
    for ((agent, chart) in screen.charts) {
        if (chart.rows.state.collectAsState().value != PartState.Empty) {
            Text(
                agent.title,
                Modifier.padding(
                    start = LocalPageSide.current,
                    end = LocalPageSide.current,
                    top = Spacing.small,
                ).semantics {
                    heading()
                },
                style = MaterialTheme.typography.labelLarge,
            )
        }
        ChartContent(chart, place, empty = null)
    }
}

@Composable
private fun ChartContent(chart: ChartPart, place: Place, empty: String?) {
    val formats = rememberFormats()
    PartContent(chart.rows, place.describe, empty) { rows ->
        val view = remember(rows, formats) { chart.question.view(rows, formats) }
        when {
            view != null -> LineChartView(view, Modifier.padding(horizontal = LocalPageSide.current))
            empty != null -> Text(empty, Modifier.padding(horizontal = LocalPageSide.current))
        }
    }
}

@Composable
private fun Interfaces(screen: DeviceScreen, place: Place) = Section(DeviceSection.INTERFACES.title) {
    PartContent(screen.interfaces, place.describe, stringResource(R.string.no_interfaces)) { rows ->
        val shown = rows.take(FIRST_ROWS)
        Rows(shown.map { InterfaceView.row(it).row }) {
            place.screens.openInterface(place.tab, screen.uid, shown[it])
        }
        if (rows.size > shown.size) {
            LinkButton(stringResource(R.string.all_interfaces)) {
                place.screens.openInterfaces(place.tab, screen.uid)
            }
        }
    }
}

/** There is nothing to see of it before a camera is known. */
@Composable
private fun Cameras(screen: DeviceScreen, place: Place) {
    LaunchedEffect(screen) { screen.cameras.show() }
    val state by screen.cameras.state.collectAsState()
    if (state == PartState.Loading || state == PartState.Empty) return
    Section(DeviceSection.CAMERAS.title) {
        PartContent(screen.cameras, place.describe, empty = null) { rows ->
            val open = { index: Int -> Camera.of(rows[index])?.let { place.screens.openCamera(place.tab, it) } ?: Unit }
            Rows(rows.map { DeviceView.camera(it).row }, open.takeIf { place.areas.canOpenCameras })
        }
    }
}

@Composable
private fun Links(screen: DeviceScreen, place: Place) = Section(DeviceSection.LINKS.title) {
    for (list in DeviceSection.LINKED_LISTS.filter(place.areas::canOpen)) {
        PageRow(list.title, { place.screens.openList(place.tab, list, screen.query(list)) }, icon = list.icon)
    }
}

/** A few rows as a part of a screen. */
@Composable
internal fun Rows(rows: List<RowView>, onOpen: ((index: Int) -> Unit)? = null) = Column {
    rows.forEachIndexed { index, row ->
        if (index > 0) HorizontalDivider()
        RowItem(row, onOpen?.let { open -> { open(index) } }, inset = LocalPageSide.current, isShort = onOpen != null)
    }
}

@Composable
fun InterfaceContent(screen: InterfaceScreen, place: Place, modifier: Modifier = Modifier) {
    val formats = rememberFormats()
    val time by screen.time.collectAsState()
    DetailPage(onRefresh = { screen.traffic?.rows?.refresh() }, modifier) {
        item { RowItem(InterfaceView.row(screen.row).row, onDetails = null, inset = LocalPageSide.current) }
        item { FieldList(InterfaceView.fields(screen.row, formats)) }
        val traffic = screen.traffic
        if (traffic != null && place.areas.canOpen(ExploreList.METRICS)) {
            item {
                Section(stringResource(R.string.traffic)) {
                    Column(Modifier.padding(horizontal = LocalPageSide.current)) { TimeChoice(time, screen::choose) }
                    ChartContent(traffic, place, stringResource(R.string.no_traffic))
                }
            }
        }
    }
}
