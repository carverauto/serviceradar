package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.explore.device.PortState
import com.serviceradar.mobile.explore.device.Traffic
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.panels.status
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
    val traffic = screen.traffic
    DetailPage(onRefresh = traffic?.let { it::refresh }, modifier) {
        item { StateOfPort(screen, formats, frame.now) }
        if (traffic != null) item { TrafficPart(screen, traffic, place, formats, frame.now) }
        item { Facts(InterfaceView.fields(screen.row, formats)) }
        item { Spacer(Modifier.height(Spacing.large)) }
    }
}

@Composable
private fun StateOfPort(screen: InterfaceScreen, formats: Formats, now: Instant) = Row(
    Modifier.padding(horizontal = LocalPageSide.current).semantics(mergeDescendants = true) {},
    Arrangement.spacedBy(10.dp),
) {
    val palette = LocalPalette.current
    val row = screen.row
    val state = InterfaceView.state(row)
    if (!isLargeText()) SignOfPort(state)
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        val color = if (state == PortState.DOWN) palette.status(Status.CRITICAL).foreground else palette.ink
        Text(InterfaceView.stateText(row), color = color, style = TypeScale.heading)
        for (line in listOfNotNull(InterfaceView.age(row, screen.isOffline, formats, now), row.text("if_alias"))) {
            Text(line, color = palette.muted, style = TypeScale.body)
        }
    }
}

/** Only a port that is down has a red one. The words beside it say the same. */
@Composable
private fun SignOfPort(state: PortState) = when (state) {
    PortState.DOWN -> DeviceSign(DeviceState.OFFLINE)

    PortState.UP, PortState.ERRORS -> DeviceSign(DeviceState.ONLINE)

    PortState.UNKNOWN -> DeviceSign(DeviceState.UNKNOWN)

    PortState.NO_LINK, PortState.OFF ->
        Icon(painterResource(R.drawable.ic_unused), null, Modifier.size(22.dp), LocalPalette.current.muted)
}

@Composable
private fun TrafficPart(
    screen: InterfaceScreen,
    traffic: Part<List<SrqlRow>>,
    place: Place,
    formats: Formats,
    now: Instant,
) = Column {
    val state by traffic.state.collectAsState()
    val choice by screen.choice.collectAsState()
    val view = remember(state, choice, formats, now) { InterfaceScreen.view(state, choice, formats, now) }
    SectionHeader(stringResource(R.string.traffic))
    SegmentRow(
        Traffic.entries.map { it.title },
        choice.direction.ordinal,
        Modifier.padding(horizontal = LocalPageSide.current),
    ) { screen.choose(Traffic.entries[it]) }
    OverTime(view, screen::choose, screen::choose, traffic::refresh, place, formats, now)
}
