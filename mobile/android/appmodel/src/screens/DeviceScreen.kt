package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Areas
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.DeviceQueries
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.MetricChart
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.everySecond
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** The rows of one query, as a section of a screen. It is empty without rows. */
internal fun Services.part(scope: CoroutineScope, query: () -> PartQuery) = Part(scope, clock) {
    val (text, limit) = query()
    srql.query(text, limit = limit).rows.ifEmpty { null }
}

/** The answer to the question of a chart for the chosen time. */
class ChartPart internal constructor(
    services: Services,
    scope: CoroutineScope,
    private val time: StateFlow<TimeRange>,
    private val chart: (TimeRange) -> MetricChart,
) {
    val rows: Part<List<SrqlRow>> = services.part(scope) { question.let { PartQuery(it.query, it.limit) } }

    /** What makes the lines from the rows. */
    val question: MetricChart
        get() = chart(time.value)
}

/** The sections of a device below what is known about itself. */
enum class DeviceSection(val title: String) {
    AVAILABILITY("Availability"),
    ALERTS("Open alerts"),
    CHARTS("Agent metrics"),
    INTERFACES("Interfaces"),
    CAMERAS("Cameras"),
    LINKS("More"),
    ;

    companion object {
        /** The logs, events and flows of the device open as lists. */
        val LINKED_LISTS = listOf(ExploreList.LOGS, ExploreList.EVENTS, ExploreList.FLOWS)

        /** Those that the user may see. */
        fun of(areas: Areas): List<DeviceSection> = entries.filter {
            when (it) {
                AVAILABILITY, INTERFACES -> true
                ALERTS -> areas.canOpen(ExploreList.ALERTS)
                CHARTS -> areas.canOpen(ExploreList.METRICS)
                CAMERAS -> areas.canSeeCameras
                LINKS -> LINKED_LISTS.any(areas::canOpen)
            }
        }
    }
}

/** A device. Each part of it loads when the user gets to see it. */
class DeviceScreen internal constructor(
    val uid: String,
    /** What to show until the device is here. */
    val title: String,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    val queries = DeviceQueries(uid)

    /** Empty when the server does not know the device. */
    val identity = Part(scope, services.clock) {
        services.srql.query(queries.identity.text, limit = queries.identity.limit).rows.firstOrNull()
    }
    val changes = services.part(scope) { queries.changes }
    val openAlerts = services.part(scope) { queries.openAlerts }
    val interfaces = services.part(scope) { queries.interfaces }
    val cameras = services.part(scope) { queries.cameras }

    private val chosen = MutableStateFlow(TimeRange.LAST_24_HOURS)

    /** The time of all [charts]. */
    val time: StateFlow<TimeRange> = chosen.asStateFlow()
    val charts: Map<MetricChart.Agent, ChartPart> = MetricChart.Agent.entries.associateWith { agent ->
        ChartPart(services, scope, time) { agent.chart(uid, it) }
    }

    override suspend fun whileShown() {
        identity.show()
        everySecond {
            identity.refreshIfDue()
            changes.refreshIfDue()
            openAlerts.refreshIfDue()
        }
    }

    fun choose(time: TimeRange) {
        if (time == chosen.value) return
        chosen.value = time
        charts.values.forEach { it.rows.restart() }
    }

    /** Loads everything again that the user has seen. */
    fun refresh() = (listOf(identity, changes, openAlerts, interfaces, cameras) + charts.values.map { it.rows })
        .forEach { it.refreshIfShown() }

    /** The query of the logs, events or flows of this device. */
    fun query(list: ExploreList): String = queries.list(list, (identity.state.value as? PartState.Shown)?.value)

    override fun alertChanged(alert: Alert) = openAlerts.change { rows -> rows.map(alert::mergedInto) }

    override fun close() = scope.cancel()
}

/** All interfaces of a device. */
class InterfacesScreen internal constructor(val uid: String, services: Services, private val scope: CoroutineScope) :
    Screen(Feature.DEVICE_DETAIL) {
    val rows = RowList(services.srql, scope, services.clock)
    private var isOpen = false

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            val (text, limit) = DeviceQueries(uid).interfaces
            rows.open(text, limit)
        }
        everySecond(rows::refreshIfDue)
    }

    override fun close() = scope.cancel()
}

/** One interface, as its [row] says. Only the chart asks the server. */
class InterfaceScreen internal constructor(
    val uid: String,
    val row: SrqlRow,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    val title = InterfaceView.title(row)
    private val chosen = MutableStateFlow(TimeRange.LAST_24_HOURS)
    val time: StateFlow<TimeRange> = chosen.asStateFlow()

    /** Null when nothing says which counters belong to it. */
    val traffic: ChartPart? = InterfaceView.index(row)?.let { index ->
        ChartPart(services, scope, time) { MetricChart.traffic(uid, index, it) }
    }

    fun choose(time: TimeRange) {
        if (time == chosen.value) return
        chosen.value = time
        traffic?.rows?.restart()
    }

    override fun close() = scope.cancel()
}
