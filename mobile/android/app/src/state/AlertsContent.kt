package com.serviceradar.mobile.state

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.AlertsScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.explore.row
import com.serviceradar.mobile.explore.state.AlertSegment
import com.serviceradar.mobile.explore.state.AlertsOverview
import com.serviceradar.mobile.explore.state.InstallationState
import com.serviceradar.mobile.explore.state.endText
import com.serviceradar.mobile.explore.state.lineText
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.ListTop
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.OpenFirst
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.WhileStarted
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** Who has which open alert. */
@Composable
fun AlertsContent(screen: AlertsScreen, place: Place, frame: Frame, opened: Screen?, modifier: Modifier = Modifier) {
    val state by place.screens.monitor.state.collectAsState()
    val segment by screen.segment.collectAsState()
    val now = frame.now
    val formats = rememberFormats()
    val overview = remember(state, now) { AlertsOverview.of(state, now) }
    val refresh = {
        if (segment == AlertSegment.RESOLVED) screen.resolved.refresh()
        place.screens.monitor.refresh(place.tab)
    }
    val open = { alert: Alert -> place.openAlert(alert, screen, opened) }
    val chosen = (opened as? AlertScreen)?.id
    val resolved = resolvedAlerts(screen, place, formats, now, chosen, open)
    val first = overview?.let { it.band.firstOrNull()?.alert ?: it.open.firstOrNull()?.alerts?.firstOrNull() }
    OpenFirst(frame, opened, first?.let { { open(it) } })
    // Then the page has room for what is over.
    val isCalm = segment == AlertSegment.OPEN && overview != null && overview.band.isEmpty() && overview.open.isEmpty()
    WhileStarted(screen, isCalm, frame.isCovered) { if (isCalm && !frame.isCovered) screen.keepResolvedFresh() }
    Column(modifier.fillMaxSize().statusBarsPadding()) {
        AlertsTop(place, frame)
        RefreshBox(state.isAsking, refresh, Modifier.weight(1f), hasStatusBar = false) {
            LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = Spacing.large)) {
                state.failure?.let { item(key = "failure") { Notice(place.describe(it), refresh) } }
                if (overview == null) {
                    if (state.failure == null) item { CenteredProgress() }
                    return@LazyColumn
                }
                item(key = "segments") { Segments(overview, segment, screen::choose) }
                when (segment) {
                    AlertSegment.OPEN -> {
                        if (isCalm) {
                            noOpenAlerts(overview)
                            resolved(LAST_RESOLVED)
                        } else {
                            openAlerts(overview, state, place, formats, now, chosen, open)
                        }
                        if (overview.hasMore) item(key = "all") { AllOpenAlerts(place) }
                    }

                    AlertSegment.SNOOZED -> {
                        if (overview.snoozed.isEmpty()) {
                            item(key = "none") { NoAlerts(stringResource(R.string.no_snoozed_alerts), null) }
                        }
                        groups(overview.snoozed, hasTitles = false, state, formats, now, chosen, open)
                    }

                    AlertSegment.RESOLVED -> resolved(Int.MAX_VALUE)
                }
            }
        }
    }
}

private const val LAST_RESOLVED = 5

@Composable
private fun AlertsTop(place: Place, frame: Frame) = ListTop(stringResource(R.string.alerts), frame.account) {
    IconButton({ place.screens.openList(place.tab, ExploreList.ALERTS) }) {
        Icon(painterResource(R.drawable.ic_search), stringResource(R.string.search))
    }
}

@Composable
private fun Segments(overview: AlertsOverview, chosen: AlertSegment, onChoose: (AlertSegment) -> Unit) {
    val segments = overview.titles.entries.toList()
    val padding = Modifier.padding(horizontal = LocalPageSide.current, vertical = Spacing.small)
    SegmentRow(segments.map { it.value }, segments.indexOfFirst { it.key == chosen }, padding) {
        onChoose(segments[it].key)
    }
}

private fun LazyListScope.openAlerts(
    overview: AlertsOverview,
    state: InstallationState,
    place: Place,
    formats: Formats,
    now: Instant,
    chosen: String?,
    onOpen: (Alert) -> Unit,
) {
    if (overview.counts.isNotEmpty()) item(key = "counts") { AlertCounts(overview.counts) }
    if (overview.band.isNotEmpty()) {
        item(key = "band") { RedBands(overview.band, overview.button, place, formats, now, onOpen) }
    }
    groups(overview.open, hasTitles = true, state, formats, now, chosen, onOpen)
}

private fun LazyListScope.groups(
    groups: List<AlertsOverview.Group>,
    hasTitles: Boolean,
    state: InstallationState,
    formats: Formats,
    now: Instant,
    chosen: String?,
    onOpen: (Alert) -> Unit,
) {
    for (group in groups) {
        if (hasTitles) item(key = group.title) { SectionHeader(group.title) }
        items(group.alerts) { alert ->
            val text = alert.lineText(state.access.email, formats, now)
            AlertLine(alert, text, now, isChosen = chosen != null && alert.id == chosen, onOpen = onOpen)
        }
    }
}

private fun LazyListScope.noOpenAlerts(overview: AlertsOverview) = item(key = "none") {
    val hint = stringResource(R.string.snoozed_elsewhere).takeIf { overview.snoozed.isNotEmpty() }
    NoAlerts(stringResource(R.string.no_open_alerts), hint)
}

@Composable
private fun NoAlerts(title: String, detail: String?) = Column(
    Modifier.padding(top = Spacing.xlarge),
    Arrangement.spacedBy(Spacing.small),
) {
    PageTitle(title, Modifier.padding(horizontal = LocalPageSide.current))
    detail?.let { PageText(it) }
}

/** The list that the user can filter goes on where this page ends. */
@Composable
private fun AllOpenAlerts(place: Place) = PageLink(
    stringResource(R.string.all_open_alerts),
    { place.screens.openList(place.tab, ExploreList.ALERTS) },
    Modifier.padding(top = Spacing.small),
)

/** What was resolved, the newest first. It gets the number of alerts to show. */
@Composable
private fun resolvedAlerts(
    screen: AlertsScreen,
    place: Place,
    formats: Formats,
    now: Instant,
    chosen: String?,
    onOpen: (Alert) -> Unit,
): LazyListScope.(limit: Int) -> Unit {
    val list = screen.resolved
    val state by list.state.collectAsState()
    val view = remember(state, formats) {
        val empty = ExploreList.ALERTS.emptyText(ExploreQuery.read(ExploreList.ALERTS, AlertsScreen.RESOLVED))
        RowsView.of(state, empty, place.describe) { row, at -> ExploreList.ALERTS.row(row, formats, at) }
    }
    return { limit ->
        val isWhole = limit == Int.MAX_VALUE
        // Below "No open alerts" one more sentence without an alert says nothing.
        if (!isWhole && view.rows.isNotEmpty()) {
            item(key = "last resolved") {
                SectionHeader(stringResource(R.string.last_resolved)) {
                    PageLink(stringResource(R.string.all), { screen.choose(AlertSegment.RESOLVED) }, isAtEnd = true)
                }
            }
        }
        view.failure?.let { item(key = "resolved failure") { Notice(it, list::retry.takeIf { view.canRetry }) } }
        view.note?.let { item(key = "note") { PageText(it) } }
        if (view.isLoading) item(key = "loading") { CenteredProgress() }
        view.empty?.takeIf { isWhole }?.let { item(key = "empty") { PageText(it) } }
        items(view.rows.take(limit)) { row ->
            val alert = remember(row.source) { Alert(row.source) }
            val end = alert.resolvedAt?.let { formats.point(it, now) }.orEmpty()
            AlertLine(alert, alert.endText(), now, end, isChosen = chosen != null && alert.id == chosen, onOpen)
        }
        if (isWhole && view.hasMore) {
            item(key = "more") {
                LaunchedEffect(state.pages) { list.loadMore() }
                Box { CenteredProgress() }
            }
        }
    }
}
