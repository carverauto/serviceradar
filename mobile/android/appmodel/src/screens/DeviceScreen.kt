package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.DeviceQueries
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.RowPage
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.Measure
import com.serviceradar.mobile.explore.device.MeasureChoice
import com.serviceradar.mobile.explore.device.PortRates
import com.serviceradar.mobile.explore.device.Rows
import com.serviceradar.mobile.explore.everySecond
import com.serviceradar.mobile.explore.lastFailure
import com.serviceradar.mobile.explore.state.DeviceCounts
import com.serviceradar.mobile.explore.state.StateDevice
import com.serviceradar.mobile.explore.state.StateQueries
import com.serviceradar.mobile.explore.state.TimeAxis
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** What the user may see of a device besides the device itself. */
data class DeviceAccess(val hasAlerts: Boolean, val hasLogs: Boolean, val hasMetrics: Boolean)

/** All that is known about a device. The parts come one by one, and those of no use are not asked for. */
class DeviceScreen internal constructor(
    val uid: String,
    /** What to show until the device is here. */
    val title: String,
    private val access: DeviceAccess,
    private val services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    private val clock = services.clock
    private val current = MutableStateFlow(DevicePage())
    private var choice = MeasureChoice()
    private var isOpen = false

    val queries = DeviceQueries(uid)

    /** Empty when the server does not know the device. */
    private val identity = Part(scope, clock) { ask(queries.identity).rows.firstOrNull() }
    private val changes = part { queries.changes }
    private val alerts = part { queries.openAlerts }.takeIf { access.hasAlerts }
    private val interfaces = part { queries.interfaces }
    private val cameras = part { queries.cameras }

    // Only of a device that is offline.
    private val lastReplies =
        part { axis()?.let { StateQueries.replyTime(uid, it) } }.takeIf { access.hasMetrics }
    private val lastLogs = part { axis()?.let { queries.lastLogs(it) } }.takeIf { access.hasLogs }
    private val site = Part(scope, clock) {
        siteName()?.let { DeviceCounts.of(ask(StateQueries.site(it)).rows) }
    }

    /** Only of a device with ports that is not offline. */
    private val rates = Part(scope, clock) { rates() }
    private val measured = mutableMapOf<Pair<Measure.Source, TimeRange>, Part<Rows>>()

    /** What the page shows. */
    val page: StateFlow<DevicePage> = current.asStateFlow()

    init {
        listOfNotNull(identity, changes, alerts, interfaces, cameras, lastReplies, lastLogs, site, rates)
            .forEach(::follow)
    }

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            listOfNotNull(identity, changes, alerts, interfaces, cameras).forEach { it.show() }
            if (access.hasMetrics) Measure.Source.entries.forEach { measured(it, TimeRange.LAST_24_HOURS).show() }
        }
        everySecond {
            val ofState = if (current.value.isOffline) listOf(lastReplies, lastLogs, site) else listOf(rates)
            (listOfNotNull(identity, changes, alerts, interfaces, cameras, chosen()) + ofState.filterNotNull())
                .forEach { it.refreshIfDue() }
        }
    }

    /** Loads everything again. */
    fun refresh() {
        listOfNotNull(identity, changes, alerts, interfaces, cameras, lastReplies, lastLogs, site, rates)
            .forEach { it.refreshIfShown() }
        measured.values.forEach { it.refreshIfShown() }
    }

    /** Loads the parts of a [section] that failed again. */
    fun retry(section: DeviceSection) = when (section) {
        DeviceSection.LAST_REPLY -> listOfNotNull(lastReplies)
        DeviceSection.AVAILABILITY -> listOf(changes)
        DeviceSection.LOGS -> listOfNotNull(lastLogs)
        DeviceSection.ALERTS -> listOfNotNull(alerts)
        DeviceSection.PORTS -> listOf(interfaces)
        DeviceSection.MEASURES -> measured.values
        DeviceSection.CAMERAS -> listOf(cameras)
        DeviceSection.BUSIEST_PORTS, DeviceSection.RELATED, DeviceSection.FACTS -> emptyList()
    }.forEach { if (it.state.value.lastFailure != null) it.refresh() }

    /** Asks again which ports had errors. */
    fun retryErrors() = rates.refresh()

    fun choose(measure: Measure) = choose(choice.copy(measure = measure))

    /** The moment is the last one of the new time then. */
    fun choose(range: TimeRange) = choose(choice.copy(range = range, at = null))

    /** Null is the last measurement. */
    fun choose(moment: Instant?) = choose(choice.copy(at = moment))

    private fun choose(next: MeasureChoice) {
        choice = next
        update()
        chosen()?.let {
            it.show()
            it.refreshIfDue()
        }
        update()
    }

    /** The query of the logs, events or flows of this device. */
    fun query(list: ExploreList): String = queries.list(list, current.value.device)

    override fun alertChanged(alert: Alert) {
        alerts?.change { it.copy(rows = it.rows.map(alert::mergedInto)) }
    }

    override fun close() = scope.cancel()

    /** Asks for what the last answer makes useful, and shows all that is here. */
    private fun update() {
        val device = (identity.state.value as? PartState.Shown)?.value
        val isOffline = device != null && StateDevice(device).isOffline
        val hasAxis = axis() != null
        if (hasAxis) listOfNotNull(lastReplies, lastLogs).forEach { it.show() }
        if (isOffline && siteName() != null) site.show()
        val hasPorts = interfaces.state.value is PartState.Shown
        if (device != null && !isOffline && hasPorts && access.hasMetrics) rates.show()
        val page = DevicePage(
            identity.state.value,
            changes.state.value,
            alerts?.state?.value,
            lastReplies?.state?.value.takeIf { hasAxis },
            lastLogs?.state?.value.takeIf { hasAxis },
            site.state.value.takeIf { isOffline },
            interfaces.state.value,
            if (access.hasMetrics) rates.state.value else PartState.Empty,
            cameras.state.value,
            Measure.Source.entries.mapNotNull { source ->
                measured[source to TimeRange.LAST_24_HOURS]?.let { source to it.state.value }
            }.toMap(),
            choice,
        )
        current.value = page.copy(measured = chosen(page)?.state?.value)
    }

    /** The measurements that are drawn. Null when there are none. */
    private fun chosen(page: DevicePage = current.value): Part<Rows>? =
        page.measure()?.let { measured(it.source, choice.range) }

    private fun measured(source: Measure.Source, range: TimeRange): Part<Rows> =
        measured.getOrPut(source to range) { part { queries.measures(source, range) }.also(::follow) }

    private fun follow(part: Part<*>) {
        scope.launch { part.state.collect { update() } }
    }

    private fun axis(): TimeAxis? = row()?.let { DevicePage.axis(it, clock.instant()) }

    private fun siteName(): String? = row()?.let(DevicePage::siteOf)

    private fun row(): SrqlRow? = (identity.state.value as? PartState.Shown)?.value

    /** Without a question it is empty. */
    private fun part(query: () -> PartQuery?): Part<Rows> = Part(scope, clock) {
        query()?.let { ask(it) }?.let { Rows(it.rows, it.next != null) }?.takeIf { it.rows.isNotEmpty() }
    }

    private suspend fun ask(query: PartQuery): SrqlResult = services.srql.query(query.text, limit = query.limit)

    private suspend fun rates(): PortRates = coroutineScope {
        val (received, sent, errors) = listOf(queries.received, queries.sent, queries.errors)
            .map { async { attempt { ask(it).rows } } }.awaitAll()
        // One direction alone would say that a port carries less than it does.
        val hasBoth = received.isSuccess && sent.isSuccess
        if (!hasBoth) errors.exceptionOrNull()?.let { throw it }
        PortRates(
            if (hasBoth) PortRates.newest(received.getOrThrow()) else emptyMap(),
            if (hasBoth) PortRates.newest(sent.getOrThrow()) else emptyMap(),
            PortRates.faulty(errors.getOrDefault(emptyList())),
            errors.exceptionOrNull() as ApiException?,
        )
    }

    companion object {
        /** What the device sent opens as lists. */
        val LISTS = listOf(ExploreList.LOGS, ExploreList.EVENTS, ExploreList.FLOWS)
    }
}

/** All ports of a [device], as its page has them. */
class PortsScreen internal constructor(
    val device: DeviceScreen,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    /** All of them, page by page, when the device has more than its page asks for. Empty otherwise. */
    val rows = RowList(services.srql, scope, services.clock)
    private var isOpen = false

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            if (device.page.value.ports()?.hasMore == true) rows.open(device.queries.allInterfaces, PAGE_SIZE)
        }
        device.whileShown()
    }

    /** What the list shows. Null until the ports are here. */
    fun ports(page: DevicePage, pages: List<RowPage>): DevicePorts? {
        if (pages.isEmpty()) return page.ports()
        val rates = (page.rates as? PartState.Shown)?.value ?: PortRates.NONE
        return DevicePorts.of(pages.flatMap { it.result.rows }, rates, page.isOffline, hasMore = true)
    }

    /** "Ports of core-sw-02" */
    fun title(page: DevicePage): String = "Ports of ${page.name ?: device.title}"

    fun refresh() {
        device.refresh()
        rows.refresh()
    }

    override fun close() = scope.cancel()

    private companion object {
        const val PAGE_SIZE = 100
    }
}
