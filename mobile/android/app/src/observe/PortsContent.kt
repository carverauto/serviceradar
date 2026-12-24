package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.state.numberOf
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.state.RefreshBox
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.rememberFormats

/** All ports of a device. The user came to look at one that works, so the page opens on those that are up. */
@Composable
fun PortsContent(screen: PortsScreen, place: Place, frame: Frame, modifier: Modifier = Modifier) {
    val page by screen.device.page.collectAsState()
    val rows by screen.rows.state.collectAsState()
    val choice by screen.choice.collectAsState()
    val formats = rememberFormats()
    val ports = remember(page, rows) { screen.ports(page, rows.pages) }
    val caption = remember(page, formats, frame.now) { PortsScreen.caption(page, formats, frame.now) }
    val failure = page.failure(DeviceSection.PORTS) ?: rows.failure?.takeIf { !rows.lacksMore }
    RefreshBox(isAsking = false, screen::refresh, modifier.fillMaxSize(), hasStatusBar = false) {
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = Spacing.large)) {
            failure?.let { item(key = "failure") { Notice(place.describe(it), screen::retry) } }
            if (ports == null) {
                if (failure == null) item(key = "loading") { CenteredProgress() }
                return@LazyColumn
            }
            caption?.let { item(key = "caption") { PageText(it, Modifier.padding(top = Spacing.xsmall)) } }
            item(key = "note") { ErrorsNote(screen.device, page) }
            item(key = "choices") {
                SegmentRow(
                    PortChoice.entries.map { ports.title(it) },
                    choice.ordinal,
                    Modifier.padding(horizontal = LocalPageSide.current)
                        .padding(top = Spacing.medium, bottom = Spacing.small),
                ) { screen.choose(PortChoice.entries[it]) }
            }
            ports.note(choice)?.let { item(key = "missing") { PageText(it, Modifier.padding(top = Spacing.small)) } }
            PortsScreen.emptyText(ports, choice, rows)?.let {
                item(key = "empty") { PageText(it, Modifier.padding(top = Spacing.small)) }
            }
            for (group in ports.groups(choice)) {
                group.title?.let { item(key = it) { GroupHeader(it, group.ports.size) } }
                items(group.ports) { port ->
                    PortLine(port, hasNumber = true, ports.namesState(choice)) {
                        place.screens.openInterface(place.tab, screen.device, port.row)
                    }
                }
            }
            if (rows.pages.isEmpty() && rows.loading != null) item(key = "rows") { CenteredProgress() }
            if (rows.lacksMore) {
                // It failed where the user is, not at the top.
                item(key = "more") {
                    rows.failure?.let {
                        Notice(place.describe(it), screen::retry, Modifier.padding(top = Spacing.medium))
                    }
                }
            } else if (rows.hasMore && rows.failure == null) {
                item(key = "more") {
                    LaunchedEffect(rows.pages) { screen.rows.loadMore() }
                    CenteredProgress()
                }
            }
        }
    }
}

@Composable
private fun GroupHeader(title: String, count: Int) = SectionHeader(title) {
    Text(numberOf(count), color = LocalPalette.current.muted, style = TypeScale.label)
}
