package com.serviceradar.mobile.observe

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.Port
import com.serviceradar.mobile.explore.device.PortState
import com.serviceradar.mobile.explore.state.numberOf
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.state.PageLink
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.NameText
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.PortBox
import com.serviceradar.mobile.ui.PortsDrawing
import com.serviceradar.mobile.ui.R as UiR
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.isLargeText
import java.time.Instant

/** The ports on the page of a device: a drawing of them, and those with a fault. A few are only rows. */
@Composable
internal fun PortsPart(
    ports: DevicePorts,
    screen: DeviceScreen,
    page: DevicePage,
    place: Place,
    formats: Formats,
    now: Instant,
) {
    val open = { port: Port -> place.screens.openInterface(place.tab, screen.uid, port.row) }
    val age = ports.age(formats, now)
    val header = if (ports.isFew) {
        stringResource(if (ports.ports.size == 1) R.string.port else R.string.ports)
    } else {
        ports.title
    }
    SectionHeader(header)
    age?.let { PageText(it, Modifier.padding(bottom = Spacing.small)) }
    if (ports.isFew) {
        for (port in ports.groups.flatMap { it.ports }) PortLine(port, hasNumber = false) { open(port) }
        ErrorsNote(screen, page)
        return
    }
    val all = if (ports.hasMore) {
        stringResource(R.string.all_ports)
    } else {
        stringResource(R.string.all_ports_of, numberOf(ports.ports.size))
    }
    val openAll = { place.screens.openPorts(place.tab, screen) }
    if (ports.drawn.isNotEmpty()) {
        Box(
            Modifier.fillMaxWidth().clickable(onClickLabel = all, onClick = openAll)
                .clearAndSetSemantics {
                    contentDescription = ports.title
                    role = Role.Button
                    onClick(all) {
                        openAll()
                        true
                    }
                }
                .padding(horizontal = LocalPageSide.current, vertical = Spacing.xsmall),
        ) { PortsDrawing(ports.drawn.map { it.box }) }
    }
    for (port in ports.faults) FaultLine(port) { open(port) }
    ErrorsNote(screen, page)
    PageLink(all, openAll)
}

/** Which ports carry most now. */
@Composable
internal fun BusiestPorts(ports: DevicePorts, screen: DeviceScreen, place: Place) {
    SectionHeader(DeviceSection.BUSIEST_PORTS.title)
    for (port in ports.busiest) {
        PortLine(port, hasNumber = false) { place.screens.openInterface(place.tab, screen.uid, port.row) }
    }
}

/** What nobody knows about the ports, and a way to ask again. */
@Composable
internal fun ErrorsNote(screen: DeviceScreen, page: DevicePage) {
    page.portsNote?.let { Notice(it, screen::retryErrors, Modifier.padding(top = Spacing.small)) }
}

@Composable
private fun FaultLine(port: Port, onOpen: () -> Unit) = Column(
    Modifier.fillMaxWidth().clickable(onClick = onOpen).semantics(mergeDescendants = true) {},
) {
    val palette = LocalPalette.current
    Row(
        Modifier.heightIn(min = 58.dp).padding(horizontal = LocalPageSide.current, vertical = 10.dp),
        Arrangement.spacedBy(14.dp),
        Alignment.CenterVertically,
    ) {
        PortSign(port.state)
        PortName(port, listOfNotNull(port.state.title, port.detail).joinToString(", "), Modifier.weight(1f))
        Icon(painterResource(R.drawable.ic_forward), contentDescription = null, tint = palette.muted)
    }
    HorizontalDivider(
        Modifier.padding(start = LocalPageSide.current + 38.dp, end = LocalPageSide.current),
        color = palette.line,
    )
}

/** A red disc with a cross, or an amber triangle. The words beside it say the same. */
@Composable
private fun PortSign(state: PortState) {
    val palette = LocalPalette.current
    val isDown = state == PortState.DOWN
    val icon = if (isDown) UiR.drawable.ic_offline else UiR.drawable.ic_sign_warning
    val color = palette.status(if (isDown) Status.CRITICAL else Status.WARNING).fill
    Icon(painterResource(icon), contentDescription = null, Modifier.size(24.dp), color)
}

@Composable
private fun PortName(port: Port, detail: String?, modifier: Modifier) = Column(modifier, Arrangement.spacedBy(2.dp)) {
    val palette = LocalPalette.current
    NameText(port.name, style = TypeScale.heading, color = palette.ink)
    if (!detail.isNullOrEmpty()) NameText(detail, style = TypeScale.detail, color = palette.muted)
}

/** A port with what it carries, or why it carries nothing. [hasNumber] for a list in which the user looks for one. */
@Composable
internal fun PortLine(port: Port, hasNumber: Boolean, onOpen: () -> Unit) = Column(
    Modifier.fillMaxWidth().clickable(onClick = onOpen).semantics(mergeDescendants = true) {},
) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    if (isLargeText()) {
        Column(Modifier.padding(horizontal = side, vertical = 10.dp), Arrangement.spacedBy(6.dp)) {
            PortName(port, port.detail, Modifier)
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) { PortEnd(port, hasBar = false) }
        }
    } else {
        Row(
            Modifier.heightIn(min = 54.dp).padding(horizontal = side, vertical = 8.dp),
            Arrangement.spacedBy(10.dp),
            Alignment.CenterVertically,
        ) {
            if (hasNumber) {
                Text(
                    port.number.orEmpty(),
                    Modifier.width(30.dp).clearAndSetSemantics {},
                    color = palette.muted,
                    style = TypeScale.label,
                )
            }
            PortName(port, port.detail, Modifier.weight(1f))
            PortEnd(port, hasBar = true)
        }
    }
    val indent = if (hasNumber && !isLargeText()) 40.dp else 0.dp
    HorizontalDivider(Modifier.padding(start = side + indent, end = side), color = palette.line)
}

@Composable
private fun PortEnd(port: Port, hasBar: Boolean) {
    val palette = LocalPalette.current
    if (port.state.isFault) {
        val word = stringResource(R.string.errors)
        val spoken = if (port.state == PortState.DOWN) Modifier else Modifier.semantics { contentDescription = word }
        Box(spoken) { PortSign(port.state) }
    }
    val load = port.load
    if (load != null && hasBar) LoadBar(load.toFloat(), Modifier.width(72.dp))
    val value = port.value
    if (value != null) {
        val place = if (load != null && hasBar) Modifier.widthIn(min = 62.dp) else Modifier
        Text(
            value,
            place,
            palette.ink,
            maxLines = 1,
            style = TypeScale.label,
            textAlign = if (hasBar) TextAlign.End else null,
        )
    } else if (port.state != PortState.ERRORS) {
        val color = if (port.state == PortState.DOWN) palette.status(Status.CRITICAL).foreground else palette.muted
        Text(port.state.title, color = color, style = TypeScale.label)
    }
}

/** How much of its speed a port carries. A port that carries anything at all shows a little of it. */
@Composable
private fun LoadBar(load: Float, modifier: Modifier) {
    val palette = LocalPalette.current
    val (ground, color) = palette.subtle to palette.chart.first()
    Canvas(modifier.height(8.dp)) {
        val round = CornerRadius(size.height / 2)
        drawRoundRect(ground, cornerRadius = round)
        val width = size.width * load.coerceIn(0f, 1f)
        if (load >
            0
        ) {
            drawRoundRect(color, size = Size(maxOf(width, size.height / 2), size.height), cornerRadius = round)
        }
    }
}

internal val Port.box: PortBox
    get() = PortBox(
        when (state) {
            PortState.DOWN -> PortBox.Kind.DOWN
            PortState.ERRORS -> PortBox.Kind.ERRORS
            PortState.UP -> PortBox.Kind.UP
            PortState.NO_LINK, PortState.OFF -> PortBox.Kind.UNUSED
            PortState.UNKNOWN -> PortBox.Kind.UNKNOWN
        },
        load?.toFloat(),
        number,
    )
