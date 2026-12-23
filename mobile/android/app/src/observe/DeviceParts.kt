package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.Measure
import com.serviceradar.mobile.explore.row
import com.serviceradar.mobile.explore.state.StateQueries
import com.serviceradar.mobile.explore.state.stateText
import com.serviceradar.mobile.state.AlertLine
import com.serviceradar.mobile.state.LogLineRow
import com.serviceradar.mobile.state.PageLink
import com.serviceradar.mobile.state.openAlert
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.PageRow
import com.serviceradar.mobile.ui.ReplyChart
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import com.serviceradar.mobile.ui.isLargeText
import java.time.Duration
import java.time.Instant

/** The parts of the page of a device. */
internal class DeviceParts(
    private val screen: DeviceScreen,
    private val page: DevicePage,
    private val place: Place,
    private val formats: Formats,
    private val now: Instant,
) {
    private val screens = place.screens

    @Composable
    fun Section(section: DeviceSection, hasFailed: Boolean = false) = Column {
        if (hasFailed) return@Column Failure(section)
        when (section) {
            DeviceSection.LAST_REPLY -> LastReply()

            DeviceSection.AVAILABILITY ->
                remember(page, now) { page.uptime(now) }?.let { Availability(it, formats, now) }

            DeviceSection.LOGS -> Logs()

            DeviceSection.ALERTS -> Alerts()

            DeviceSection.PORTS ->
                remember(page) { page.ports() }?.let { PortsPart(it, screen, page, place, formats, now) }

            DeviceSection.MEASURES -> MeasurePart(screen, page, place, formats, now)

            DeviceSection.BUSIEST_PORTS -> remember(page) { page.ports() }?.let { BusiestPorts(it, screen, place) }

            DeviceSection.CAMERAS -> Cameras()

            DeviceSection.RELATED -> Related()

            DeviceSection.FACTS -> page.view(formats, now)?.let { Facts(it.fields) }
        }
    }

    /** What did not come, and a way to ask again. */
    @Composable
    private fun Failure(section: DeviceSection) {
        SectionHeader(section.heading)
        page.failure(section)?.let { Notice(place.describe(it), { screen.retry(section) }) }
    }

    @Composable
    private fun LastReply() {
        val reply = remember(page, now) { page.lastReply(now) } ?: return
        val drawing = remember(reply) {
            LimitDrawing.of(reply.samples, limit = null, reply.axis.end, reply.axis.start, hasZero = true)
        } ?: return
        val title = reply.title(formats, now)
        SectionHeader(title)
        // Larger text says all of it in the title.
        if (isLargeText()) return
        val isNow = Duration.between(reply.axis.end, now) < AS_NOW
        val end = if (isNow) stringResource(R.string.now) else formats.point(reply.axis.end, now)
        ReplyChart(drawing, reply.at, title, Measure.REPLY_TIME::text, { formats.point(it, now) }, end)
    }

    /** What else is offline at the place of a device that is offline. */
    @Composable
    fun Site() {
        val text = page.siteText() ?: return
        val open = page.device?.let(DevicePage::siteOf)?.let { site ->
            { screens.openList(place.tab, ExploreList.DEVICES, StateQueries.offlineList(site)) }
        }
        PageRow(text, open, icon = R.drawable.ic_place, isFault = true)
    }

    @Composable
    private fun Logs() {
        val lines = remember(page, formats, now) { page.logs(formats, now) }
        val axis = page.device?.let { DevicePage.axis(it, now) } ?: return
        SectionHeader(DeviceSection.LOGS.heading) {
            val query = StateQueries.logsList(listOf(screen.uid), axis)
            PageLink(
                stringResource(R.string.all_lines),
                { screens.openList(place.tab, ExploreList.LOGS, query) },
                isAtEnd = true,
            )
        }
        for (line in lines) {
            LogLineRow(line) {
                screens.openRow(place.tab, ExploreList.LOGS, ExploreList.LOGS.row(line.row, formats, now))
            }
        }
    }

    @Composable
    private fun Alerts() {
        SectionHeader(DeviceSection.ALERTS.title)
        for (alert in page.openAlerts()) {
            AlertLine(alert, alert.stateText(place.areas.state.email, formats, now), now) { opened ->
                opened.id?.let { screens.openAlert(place.tab, it, opened.title) }
            }
        }
    }

    @Composable
    private fun Cameras() {
        SectionHeader(DeviceSection.CAMERAS.title)
        val rows = page.cameras()
        val open = { index: Int -> Camera.of(rows[index])?.let { screens.openCamera(place.tab, it) } ?: Unit }
        Rows(rows.map { DeviceView.camera(it).row }, open.takeIf { place.areas.canOpenCameras })
    }

    /** All that the device sent, and what was wrong with it before. */
    @Composable
    private fun Related() {
        SectionHeader(DeviceSection.RELATED.title)
        for (list in DeviceScreen.LISTS.filter(place.areas::canOpen)) {
            PageRow(list.title, { screens.openList(place.tab, list, screen.query(list)) }, icon = list.icon)
        }
        if (place.areas.canOpen(ExploreList.ALERTS)) {
            PageRow(
                stringResource(R.string.all_alerts),
                { screens.openList(place.tab, ExploreList.ALERTS, screen.queries.allAlerts()) },
                icon = ExploreList.ALERTS.icon,
            )
        }
        BrowserButton(DeviceView.page(screen.uid), place)
    }

    private companion object {
        val AS_NOW: Duration = Duration.ofMinutes(2)
    }
}

/** What stands above a part, where its name alone says too little. */
private val DeviceSection.heading: String
    get() = if (this == DeviceSection.LOGS) "Last log lines" else title
