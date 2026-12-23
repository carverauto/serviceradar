package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.PortsSegment
import com.serviceradar.mobile.explore.state.numberOf
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.state.RefreshBox
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.rememberFormats

/** All ports of a device: first those with a fault, then by their load. */
@Composable
fun PortsContent(screen: PortsScreen, place: Place, frame: Frame, modifier: Modifier = Modifier) {
    val page by screen.device.page.collectAsState()
    val rows by screen.rows.state.collectAsState()
    var chosen by rememberSaveable { mutableStateOf(PortsSegment.ALL) }
    val formats = rememberFormats()
    val ports = remember(page, rows) { screen.ports(page, rows.pages) }
    val loads = remember(page, formats, frame.now) { page.portsState(formats, frame.now) }
    val failure = page.failure(DeviceSection.PORTS) ?: rows.failure
    RefreshBox(isAsking = false, screen::refresh, modifier.fillMaxSize(), hasStatusBar = false) {
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = Spacing.large)) {
            failure?.let { item(key = "failure") { Notice(place.describe(it), screen::refresh) } }
            if (ports == null) {
                if (failure == null) item(key = "loading") { CenteredProgress() }
                return@LazyColumn
            }
            item(key = "title") {
                PageText(listOfNotNull(ports.title, loads).joinToString(". "), Modifier.padding(top = Spacing.xsmall))
            }
            item(key = "note") { ErrorsNote(screen.device, page) }
            val segments = ports.segments.entries.toList()
            val segment = chosen.takeIf { it in ports.segments } ?: PortsSegment.ALL
            if (segments.isNotEmpty()) {
                item(key = "segments") {
                    SegmentRow(
                        segments.map { "${it.key.title} ${numberOf(it.value)}" },
                        segments.indexOfFirst { it.key == segment },
                        Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.medium),
                    ) { chosen = segments[it].key }
                }
            }
            for (group in ports.groups(segment)) {
                group.title?.let { item(key = it) { SectionHeader(it) } }
                items(group.ports) { port ->
                    PortLine(port, hasNumber = true) {
                        place.screens.openInterface(place.tab, screen.device.uid, port.row)
                    }
                }
            }
            if (rows.hasMore && rows.failure == null) {
                item(key = "more") {
                    LaunchedEffect(rows.pages) { screen.rows.loadMore() }
                    CenteredProgress()
                }
            }
        }
    }
}
