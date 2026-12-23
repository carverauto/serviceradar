package com.serviceradar.mobile.state

import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.screens.HomeScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.CameraState
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.state.FailureLine
import com.serviceradar.mobile.explore.state.HomeField
import com.serviceradar.mobile.explore.state.HomeField.Situation
import com.serviceradar.mobile.explore.state.HomeOutage
import com.serviceradar.mobile.explore.state.InstallationState
import com.serviceradar.mobile.explore.state.LastHours
import com.serviceradar.mobile.explore.state.StateQueries
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.BrandMark
import com.serviceradar.mobile.ui.CountBar
import com.serviceradar.mobile.ui.CountBars
import com.serviceradar.mobile.ui.EventItem
import com.serviceradar.mobile.ui.EventList
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.PageRow
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.StatusBarOnField
import com.serviceradar.mobile.ui.Verdict
import com.serviceradar.mobile.ui.drawing.EventMark
import com.serviceradar.mobile.ui.isLargeText
import com.serviceradar.mobile.ui.rememberFormats
import com.serviceradar.mobile.video.CameraTiles
import com.serviceradar.mobile.video.Filters
import java.time.Instant

/** What is broken, and what happened in the last hours. */
@Composable
fun HomeContent(screen: HomeScreen, place: Place, frame: Frame, opened: Screen?, modifier: Modifier = Modifier) {
    val state by place.screens.monitor.state.collectAsState()
    val formats = rememberFormats()
    val now = frame.now
    val field = remember(state, formats, now) { HomeField.of(state, place.installation, formats, now) }
    if (field.situation == Situation.CAMERAS) return CamerasHome(screen, state, formats, place, frame, opened, modifier)
    val list = rememberLazyListState()
    val isAtTop by remember(list) { derivedStateOf { list.firstVisibleItemIndex == 0 } }
    StatusBarOnField(field.situation.isOnField && !frame.isCovered && isAtTop)
    val open = { alert: Alert -> place.openAlert(alert, screen, opened) }
    // An old state is told as it was then.
    val isOld = field.situation == Situation.OLD
    val at = HomeOutage.at(state, now)
    Box(modifier.fillMaxSize()) {
        RefreshBox(state.isAsking, { place.screens.monitor.refresh(place.tab) }, Modifier.fillMaxSize()) {
            LazyColumn(Modifier.fillMaxSize(), list, PaddingValues(bottom = Spacing.large)) {
                item(key = "field") { HomeFieldPart(field, state, formats, place, frame, open) }
                item(key = "others") { AlsoOffline(HomeOutage.others(state, now), place) }
                if (field.situation == Situation.EMPTY) {
                    item(key = "ways") { WaysToAddDevices() }
                } else if (state.access.hasAlerts && state.home != null) {
                    item(key = "hours") { LastHoursPart(state, isOld, formats, at, now, open) }
                    item(key = "alerts") {
                        PageLink(stringResource(R.string.all_alerts), { frame.select(Tab.ALERTS) })
                    }
                }
                item(key = "types") { AllByType(HomeOutage.allByType(state)) }
            }
        }
        // The status bar has the ground of the page when the field has gone.
        if (!isAtTop) StatusBarGround()
    }
}

/** The mark, the name of the installation, which leads to the others, and the account. */
@Composable
internal fun HomeTop(name: String, isOnField: Boolean, frame: Frame) {
    val isLarge = isLargeText()
    val side = LocalPageSide.current
    val installation = @Composable { modifier: Modifier ->
        val label = stringResource(R.string.switch_installation)
        Row(
            modifier.clickable(onClickLabel = label, onClick = frame.openInstallations).heightIn(min = 48.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                name,
                Modifier.weight(1f, fill = false),
                fontWeight = FontWeight.SemiBold,
                overflow = TextOverflow.MiddleEllipsis,
                maxLines = 1,
                style = TypeScale.label,
            )
            Icon(painterResource(R.drawable.ic_down), contentDescription = null, Modifier.size(20.dp))
        }
    }
    Column(Modifier.statusBarsPadding()) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(start = side, end = side - 12.dp),
            Arrangement.spacedBy(10.dp),
            Alignment.CenterVertically,
        ) {
            BrandMark(isOnField = isOnField)
            if (isLarge) Spacer(Modifier.weight(1f)) else Box(Modifier.weight(1f)) { installation(Modifier) }
            frame.account()
        }
        if (isLarge) installation(Modifier.padding(horizontal = side))
    }
}

/** What is offline besides the sentence. */
@Composable
private fun AlsoOffline(others: List<HomeOutage.Other>, place: Place) {
    if (others.isEmpty()) return
    Column {
        SectionHeader(stringResource(R.string.also_offline))
        for (other in others) {
            val open = other.site?.let { site ->
                { place.screens.openList(place.tab, ExploreList.DEVICES, StateQueries.offlineList(site)) }
            }
            // Nobody has to answer these, so only the symbol is red.
            PageRow(
                other.text,
                open,
                icon = if (open == null) R.drawable.ic_devices else R.drawable.ic_place,
                isFault = true,
            )
        }
    }
}

/** How many devices of which type there are, while none of them is offline. */
@Composable
private fun AllByType(lines: List<FailureLine>) {
    if (lines.isEmpty()) return
    Column {
        SectionHeader(stringResource(R.string.devices_by_type))
        CountBars(lines.map { CountBar(it.name, it.count, "%,d".format(it.count)) }, isFault = false)
    }
}

/** The first steps with a new installation. The user takes them in the browser. */
@Composable
internal fun WaysToAddDevices() = Column {
    SectionHeader(stringResource(R.string.ways_to_add))
    Way(R.string.way_agent, R.string.way_agent_detail, R.drawable.ic_devices)
    Way(R.string.way_controller, R.string.way_controller_detail, R.drawable.ic_wifi)
    Way(R.string.way_cameras, R.string.way_cameras_detail, R.drawable.ic_cameras)
}

@Composable
private fun Way(@StringRes title: Int, @StringRes detail: Int, @DrawableRes icon: Int) = Row(
    Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}
        .padding(horizontal = LocalPageSide.current, vertical = 10.dp),
    Arrangement.spacedBy(14.dp),
) {
    val palette = LocalPalette.current
    if (!isLargeText()) Icon(painterResource(icon), contentDescription = null, Modifier.size(24.dp), palette.ink)
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(stringResource(title), color = palette.ink, style = TypeScale.heading)
        Text(stringResource(detail), color = palette.muted, style = TypeScale.detail)
    }
}

/** [at] is the end of the hours, which is not now for an old state. */
@Composable
private fun LastHoursPart(
    state: InstallationState,
    isOld: Boolean,
    formats: Formats,
    at: Instant,
    now: Instant,
    onOpen: (Alert) -> Unit,
) = Column {
    val lines = remember(state, formats, at) { LastHours.of(state, formats, at) }
    SectionHeader(stringResource(R.string.last_hours)) {
        if (isOld) {
            Text(
                stringResource(R.string.until, formats.point(at, now)),
                color = LocalPalette.current.muted,
                style = TypeScale.detail,
            )
        }
    }
    if (lines.isEmpty()) return@Column PageText(LastHours.emptyText(state))
    val items = lines.mapIndexed { index, line ->
        val sign = line.alert.sign(at).takeIf { line.mark is EventMark.Open }
        EventItem("$index", formats.point(line.at, now), line.title, line.detail, line.mark, sign)
    }
    EventList(items) { onOpen(lines[it.toInt()].alert) }
}

/** The user sees neither devices nor alerts, so the cameras come first. */
@Composable
private fun CamerasHome(
    screen: HomeScreen,
    state: InstallationState,
    formats: Formats,
    place: Place,
    frame: Frame,
    opened: Screen?,
    modifier: Modifier,
) = Column(modifier) {
    HomeTop(place.installation, isOnField = false, frame)
    val cameras = screen.cameras
    if (cameras == null) {
        PageTitle(stringResource(R.string.no_state_title), Modifier.padding(horizontal = LocalPageSide.current))
        PageText(stringResource(R.string.no_state), Modifier.padding(top = Spacing.small))
    } else {
        val filter by cameras.state.collectAsState()
        val rows by cameras.rows.state.collectAsState()
        val start by cameras.start.collectAsState()
        val edge = when (CameraState.worst(start?.notOnline.orEmpty() + rows.pages.flatMap { it.result.rows })) {
            Severity.OK, null -> FieldState.PLAIN
            Severity.CRITICAL -> FieldState.CRITICAL_EDGE
            else -> FieldState.WARNING_EDGE
        }
        CameraTiles(screen, cameras, place, frame, opened, isHome = true) { sentence ->
            // The way back from those that are not online.
            if (!filter.query.isPlain) Filters(cameras)
            val field = HomeField.of(state, place.installation, formats, frame.now, sentence)
            field.title?.let {
                StateField(edge) { Verdict(it, field.detail.orEmpty(), isSmall = true) }
            }
        }
    }
}

internal val Situation.isOnField: Boolean
    get() = this == Situation.CRITICAL || this == Situation.CALM
