package com.serviceradar.mobile.observe

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.DevicesScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.RowPages
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.explore.Stale
import com.serviceradar.mobile.explore.device.DeviceRow
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.explore.device.DevicesChoice
import com.serviceradar.mobile.explore.device.DevicesSegment
import com.serviceradar.mobile.explore.device.DevicesTally
import com.serviceradar.mobile.explore.device.SiteCount
import com.serviceradar.mobile.explore.row
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.state.PageLink
import com.serviceradar.mobile.state.RefreshBox
import com.serviceradar.mobile.state.WaysToAddDevices
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.DeviceTicks
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.ListTop
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.NameText
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.OpenFirst
import com.serviceradar.mobile.ui.SearchToggle
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.chosenGround
import com.serviceradar.mobile.ui.drawing.withWholeUnits
import com.serviceradar.mobile.ui.isLargeText
import com.serviceradar.mobile.ui.rememberFormats
import com.serviceradar.mobile.ui.ticksAcross

/** How many devices there are at each site, and those that are online, offline or all of them. */
@Composable
fun DevicesContent(screen: DevicesScreen, place: Place, frame: Frame, opened: Screen?, modifier: Modifier = Modifier) {
    val pages by screen.rows.state.collectAsState()
    val counted by screen.tally.collectAsState()
    val old by screen.stale.collectAsState()
    val choice by screen.choice.collectAsState()
    val isAsking by screen.isAsking.collectAsState()
    val filter by screen.filter.state.collectAsState()
    val list = rememberLazyListState()
    var isSearching by rememberSaveable { mutableStateOf(false) }
    val showsAllSites = rememberSaveable { mutableStateOf(false) }
    val siteColumns = if (isLargeText()) 1 else 2
    val hasFilters = isSearching || !filter.isPlain
    val formats = rememberFormats()
    val now = frame.now
    val empty = screen.emptyText(place.installation)
    val view = remember(pages, empty, formats) {
        RowsView.of(pages, empty, place.describe) { row, at ->
            ExploreList.DEVICES.row(row, formats, at)
        }
    }
    val tally = counted.takeIf { filter.isPlain }
    // There is nothing to look for.
    val isEmpty = view.empty != null && screen.hasNoDevices
    val segments = screen.segments.entries.toList()
    val failure = Stale.of(old.takeIf { tally != null }, pages)?.text(place.describe, formats, now) ?: view.failure
    val groups = remember(view, tally, choice, formats, now) {
        screen.groups(view.rows, isWhole = !view.hasMore, formats, now)
    }
    val chosen = (opened as? DeviceScreen)?.uid
    val open = { row: ExploreRow ->
        if (row.key != chosen) place.openAfter(screen) { place.screens.openRow(place.tab, ExploreList.DEVICES, row) }
    }
    OpenFirst(frame, opened, groups.firstOrNull()?.rows?.firstOrNull()?.let { { open(it.row) } })
    Column(modifier.fillMaxSize().statusBarsPadding()) {
        ListTop(stringResource(R.string.devices), frame.account) {
            if (hasFilters) EditQuery { place.screens.openEditor(place.tab, screen.text) }
            if (hasFilters || !isEmpty) {
                SearchToggle(hasFilters) {
                    isSearching = it
                    if (it) list.requestScrollToItem(0) else screen.filter.reset()
                }
            }
        }
        RefreshBox(isAsking || view.isRefreshing, screen::refresh, Modifier.weight(1f), hasStatusBar = false) {
            LazyColumn(Modifier.fillMaxSize(), list, PaddingValues(bottom = Spacing.large)) {
                item(key = "top") {
                    // With some height it stays the first item in sight when it grows.
                    Column(Modifier.heightIn(min = 1.dp)) {
                        if (hasFilters) Filters(screen.filter)
                        if (failure != null) {
                            Notice(failure, screen::retry, Modifier.padding(top = Spacing.small))
                        } else {
                            RowPages.oldAge(pages.pages, formats, now)?.let { Note(it) }
                        }
                        view.note?.let { Note(it) }
                    }
                }
                tally?.let { sites(it, choice, screen, showsAllSites, siteColumns) }
                segments(segments, screen)
                if (view.isLoading) item(key = "loading") { CenteredProgress() }
                view.empty?.let { item(key = "empty") { TabText(it) } }
                if (isEmpty) item(key = "ways") { WaysToAddDevices() }
                for (group in groups) {
                    item(key = group.title ?: "devices") {
                        group.title?.let { SectionHeader(it) } ?: Spacer(Modifier.height(Spacing.small))
                    }
                    items(group.rows, key = { it.row.key ?: it.name }) {
                        DeviceLine(it, isChosen = it.row.key == chosen) { open(it.row) }
                    }
                }
                if (pages.lacksMore) {
                    // It failed where the user is, not at the top.
                    item(key = "more") { Notice(view.failure.orEmpty(), screen::retry) }
                } else if (view.hasMore) {
                    item(key = "more") {
                        LaunchedEffect(pages.pages) { screen.rows.loadMore() }
                        CenteredProgress()
                    }
                }
            }
        }
    }
}

@Composable
private fun EditQuery(onEdit: () -> Unit) =
    IconButton(onEdit) { Icon(painterResource(R.drawable.ic_query), stringResource(R.string.edit_query)) }

private fun LazyListScope.sites(
    tally: DevicesTally,
    choice: DevicesChoice,
    screen: DevicesScreen,
    showsAll: MutableState<Boolean>,
    columns: Int,
) {
    val single = tally.sites.firstOrNull { it.site != null && it.site == choice.site }
    if (single != null) {
        item(key = "all sites") {
            PageLink(stringResource(R.string.all_sites), { screen.chooseSite(null) }, icon = R.drawable.ic_back)
        }
        item(key = "site ${single.name}") {
            SiteLine(single, ticksAcross(listOf(single.counts.total)), onChoose = null)
        }
    } else {
        // Those with trouble have lines of their own. The rest of the calm ones waits for a tap.
        val (faulty, calm) = (if (showsAll.value) tally.sites else tally.firstSites).partition { it.hasTrouble }
        val across = ticksAcross(faulty.map { it.counts.total })
        items(faulty, key = { "site ${it.name}" }) { SiteLine(it, across) { screen.chooseSite(it.site) } }
        val quiet = ticksAcross(calm.map { it.counts.total })
        items(calm.chunked(columns), key = { "calm ${it.first().name}" }) { line ->
            CalmSites(line, columns, quiet) { screen.chooseSite(it.site) }
        }
        tally.moreSites?.let {
            item(key = "more sites") {
                val text = if (showsAll.value) stringResource(R.string.fewer_sites) else it
                PageLink(text, { showsAll.value = !showsAll.value })
            }
        }
    }
}

/** Nothing when there is nothing to choose from. */
private fun LazyListScope.segments(segments: List<Map.Entry<DevicesSegment, Int?>>, screen: DevicesScreen) {
    val chosen = screen.segment
    if (segments.isEmpty()) return
    item(key = "segments") {
        SegmentRow(
            segments.map { it.key.withCount(it.value) },
            segments.indexOfFirst { it.key == chosen },
            Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.medium),
        ) { screen.choose(segments[it].key) }
    }
}

/** No query finds the devices without a site, so that line cannot be pressed. */
@Composable
private fun Modifier.siteChoice(site: SiteCount, onChoose: (() -> Unit)?): Modifier =
    if (site.site == null || onChoose == null) {
        semantics(mergeDescendants = true) {}
    } else {
        clickable(role = Role.Button, onClick = onChoose).semantics(mergeDescendants = true) {}
    }

/** A site where something is wrong, or the only one. */
@Composable
private fun SiteLine(site: SiteCount, across: Int, onChoose: (() -> Unit)?) {
    val palette = LocalPalette.current
    val color = if (site.hasTrouble) palette.status(Status.CRITICAL).foreground else palette.ink
    val text = @Composable { Text(site.text, color = color, fontWeight = FontWeight.SemiBold, style = TypeScale.label) }
    val name = @Composable { inner: Modifier ->
        NameText(site.name, inner, TypeScale.heading, palette.ink, maxLines = 2)
    }
    Column(
        Modifier.fillMaxWidth().siteChoice(site, onChoose)
            .padding(horizontal = LocalPageSide.current, vertical = 10.dp),
        Arrangement.spacedBy(6.dp),
    ) {
        if (isLargeText()) {
            name(Modifier)
            text()
        } else {
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                name(Modifier.weight(1f))
                text()
            }
            DeviceTicks(site.counts.offline, site.counts.unknown, site.counts.online, across)
        }
    }
}

/** Sites where no device is offline: their name, their number, and a tick for each device. Many are one bar. */
@Composable
private fun CalmSites(sites: List<SiteCount>, columns: Int, across: Int, onChoose: (SiteCount) -> Unit) = Row(
    Modifier.padding(horizontal = LocalPageSide.current - Spacing.small),
    Arrangement.spacedBy(Spacing.small),
) {
    val palette = LocalPalette.current
    for (site in sites) {
        Column(
            Modifier.weight(1f).clip(RoundedCornerShape(Radius.small)).siteChoice(site) { onChoose(site) }
                .heightIn(min = 48.dp).padding(horizontal = Spacing.small, vertical = Spacing.xsmall),
            Arrangement.Center,
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(Spacing.small)) {
                NameText(site.name, Modifier.weight(1f), TypeScale.label, palette.ink, maxLines = 2)
                Text(site.text, color = palette.muted, style = TypeScale.label)
            }
            if (columns > 1) DeviceTicks(offline = 0, site.counts.unknown, site.counts.online, across)
        }
    }
    repeat(columns - sites.size) { Spacer(Modifier.weight(1f)) }
}

/** A device of the list, with how long it is offline. */
@Composable
internal fun DeviceLine(device: DeviceRow, isChosen: Boolean, onOpen: () -> Unit) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val isLarge = isLargeText()
    val words = @Composable { inner: Modifier ->
        Column(inner, Arrangement.spacedBy(2.dp)) {
            NameText(device.name, style = TypeScale.heading, color = palette.ink)
            device.detail?.let { NameText(it, style = TypeScale.detail, color = palette.muted) }
        }
    }
    Column(
        chosenGround(isChosen).fillMaxWidth().clickable(onClick = onOpen).semantics(mergeDescendants = true) {}
            .padding(horizontal = side),
    ) {
        if (isLarge) {
            Column(Modifier.padding(vertical = 10.dp), Arrangement.spacedBy(2.dp)) {
                words(Modifier)
                Row(Modifier, Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
                    if (device.namesState) DeviceSign(device.state)
                    Text(device.value.withWholeUnits, color = palette.ink, style = TypeScale.label)
                }
                device.below?.let { Text(it.withWholeUnits, color = palette.muted, style = TypeScale.caption) }
            }
        } else {
            Row(
                Modifier.heightIn(min = 64.dp).padding(vertical = 10.dp),
                Arrangement.spacedBy(12.dp),
                Alignment.CenterVertically,
            ) {
                DeviceMark(device)
                words(Modifier.weight(1f))
                Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    val weight = if (device.state == DeviceState.OFFLINE) FontWeight.Bold else FontWeight.Medium
                    Text(device.value.withWholeUnits, color = palette.ink, fontWeight = weight, style = TypeScale.label)
                    device.below?.let { Text(it.withWholeUnits, color = palette.muted, style = TypeScale.caption) }
                }
            }
        }
        HorizontalDivider(Modifier.padding(start = if (isLarge) 0.dp else 40.dp), color = palette.line)
    }
}

/** The kind of the device, with a sign for its state. A list of devices that are online needs none. */
@Composable
private fun DeviceMark(device: DeviceRow) = Box(Modifier.size(30.dp)) {
    val palette = LocalPalette.current
    Icon(painterResource(device.icon), contentDescription = null, Modifier.size(24.dp), palette.ink)
    if (device.state == DeviceState.ONLINE && !device.namesState) return@Box
    Box(Modifier.align(Alignment.BottomEnd).size(18.dp).background(palette.canvas, CircleShape), Alignment.Center) {
        DeviceSign(device.state, size = 16.dp)
    }
}

/** The first word that is part of the type counts. */
private val ICONS = listOf(
    "switch" to R.drawable.ic_switch,
    "router" to R.drawable.ic_router,
    "firewall" to R.drawable.ic_firewall,
    "access point" to R.drawable.ic_wifi,
    "wireless" to R.drawable.ic_wifi,
    "wi-fi" to R.drawable.ic_wifi,
    "controller" to R.drawable.ic_controller,
    "ups" to R.drawable.ic_power,
    "power" to R.drawable.ic_power,
    "camera" to R.drawable.ic_cameras,
    "printer" to R.drawable.ic_printer,
    "storage" to R.drawable.ic_storage,
    "nas" to R.drawable.ic_storage,
    "server" to R.drawable.ic_server,
    "host" to R.drawable.ic_server,
    "hypervisor" to R.drawable.ic_server,
    "phone" to R.drawable.ic_phone,
    "laptop" to R.drawable.ic_laptop,
    "desktop" to R.drawable.ic_desktop,
    "workstation" to R.drawable.ic_desktop,
    "tablet" to R.drawable.ic_tablet,
    "clock" to R.drawable.ic_clock,
    "sensor" to R.drawable.ic_sensor,
    "meter" to R.drawable.ic_sensor,
    "reader" to R.drawable.ic_badge,
    "badge" to R.drawable.ic_badge,
)

private val DeviceRow.icon: Int
    get() {
        val type = row.source.text("device_type").orEmpty().lowercase().replace('_', ' ')
        return ICONS.firstOrNull { (word) -> word in type }?.second ?: R.drawable.ic_devices
    }
