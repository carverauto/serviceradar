package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.explore.device.MeasureLine
import com.serviceradar.mobile.explore.device.Traffic
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.isLargeText
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** A port of a device: its state, its traffic, and what else is known about it. */
@Composable
fun InterfaceContent(screen: InterfaceScreen, place: Place, frame: Frame, modifier: Modifier = Modifier) {
    val formats = rememberFormats()
    val traffic = screen.traffic.takeIf { place.areas.canOpen(ExploreList.METRICS) }
    DetailPage(onRefresh = traffic?.let { it::refresh }, modifier) {
        item { PortState(screen.row) }
        if (traffic != null) item { TrafficPart(screen, traffic, place, formats, frame.now) }
        item { Facts(InterfaceView.fields(screen.row, formats)) }
        item { Spacer(Modifier.height(Spacing.large)) }
    }
}

@Composable
private fun PortState(port: SrqlRow) = Row(
    Modifier.padding(horizontal = LocalPageSide.current).semantics(mergeDescendants = true) {},
    Arrangement.spacedBy(10.dp),
) {
    val palette = LocalPalette.current
    val state = when (InterfaceView.severity(port)) {
        Severity.OK -> DeviceState.ONLINE
        Severity.CRITICAL -> DeviceState.OFFLINE
        else -> DeviceState.UNKNOWN
    }
    if (!isLargeText()) DeviceSign(state)
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        val color = if (state == DeviceState.OFFLINE) palette.status(Status.CRITICAL).foreground else palette.ink
        Text(InterfaceView.state(port), color = color, style = TypeScale.heading)
        port.text("if_alias")?.let { Text(it, color = palette.muted, style = TypeScale.body) }
    }
}

@Composable
private fun TrafficPart(
    screen: InterfaceScreen,
    traffic: Part<List<SrqlRow>>,
    place: Place,
    formats: Formats,
    now: Instant,
) = Column {
    LaunchedEffect(traffic) { traffic.show() }
    val state by traffic.state.collectAsState()
    val range by screen.time.collectAsState()
    var direction by rememberSaveable { mutableStateOf(Traffic.IN) }
    var at by remember(range) { mutableStateOf<Instant?>(null) }
    val line = remember(state, direction, range, now) {
        when (val answer = state) {
            is PartState.Shown -> MeasureLine(range, direction.samples(answer.value), now)
            PartState.Empty -> MeasureLine(range, emptyList(), now)
            else -> null
        }
    }
    SectionHeader(stringResource(R.string.traffic))
    val failure = (state as? PartState.Failed)?.error ?: (state as? PartState.Shown)?.failure
    failure?.let { PageText(place.describe(it), Modifier.padding(bottom = Spacing.small)) }
    SegmentRow(
        Traffic.entries.map { it.title },
        direction.ordinal,
        Modifier.padding(horizontal = LocalPageSide.current),
    ) { direction = Traffic.entries[it] }
    val retry = traffic::refresh.takeIf { state is PartState.Failed }
    OverTime(direction.title, Traffic::text, line, at, range, screen::choose, { at = it }, retry, formats, now)
}
