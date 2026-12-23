package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.SrqlApi
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.DeviceQueries
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.ui.drawing.Sample
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.temporal.ChronoUnit
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch

/** What the installation knows about the time around an alert. What it does not know is null or empty. */
data class AlertAround(
    val axis: TimeAxis?,
    val device: StateDevice? = null,
    val replies: List<Sample> = emptyList(),
    val metric: List<Sample> = emptyList(),
    /** The devices at the site of the device. */
    val site: DeviceCounts? = null,
    val offline: List<StateDevice> = emptyList(),
    val others: List<Alert> = emptyList(),
    val logs: List<SrqlRow> = emptyList(),
    /** The devices that wrote them. */
    val logDevices: List<String> = emptyList(),
    /** Only then the lines can be counted. */
    val hasAllLogs: Boolean = false,
    val isLoading: Boolean = true,
    /** Why a part is missing. */
    val failure: ApiException? = null,
) {
    companion object {
        private val BEFORE: Duration = Duration.ofMinutes(30)
        private val AFTER: Duration = Duration.ofMinutes(15)

        /** From half an hour before the alert until now, or until a quarter of an hour after its end. */
        fun axis(alert: Alert, now: Instant): TimeAxis? {
            val raised = alert.triggeredAt ?: return null
            val end = alert.resolvedAt?.takeIf { alert.isResolved }?.plus(AFTER)?.coerceAtMost(now) ?: now
            val start = (raised - BEFORE).truncatedTo(ChronoUnit.MINUTES)
            return TimeAxis(start, maxOf(end.truncatedTo(ChronoUnit.MINUTES), start + Duration.ofMinutes(1)))
        }
    }
}

/** Asks for what was around an alert, and shows each answer when it is here. */
class AroundLoader(private val srql: SrqlApi, private val clock: Clock) {
    suspend fun load(alert: Alert, show: (AlertAround) -> Unit) = Round(alert, show).run()

    private inner class Round(private val alert: Alert, private val show: (AlertAround) -> Unit) {
        private val axis = AlertAround.axis(alert, clock.instant())
        private var around = AlertAround(axis)

        private fun change(edit: AlertAround.() -> AlertAround) {
            around = around.edit()
            show(around)
        }

        suspend fun run() {
            alert.deviceUid?.let { load(it) }
            change { copy(isLoading = false) }
        }

        private suspend fun load(uid: String) = coroutineScope {
            val device = async { rows(DeviceQueries(uid).identity).firstOrNull()?.let(::StateDevice) }
            if (axis != null) {
                launch { series(StateQueries.replyTime(uid, axis)).let { change { copy(replies = replies(it)) } } }
                alert.row.text("metric_name")?.let { name ->
                    launch {
                        series(StateQueries.metric(uid, name, axis)).let { change { copy(metric = samples(it)) } }
                    }
                }
            }
            val found = device.await()
            change { copy(device = found) }
            val offline = found?.site?.takeUnless { alert.isResolved }?.let { atSite(it) }.orEmpty()
            val uids = offline.mapNotNull { it.uid }.ifEmpty { listOf(uid) }
            launch {
                val others = rows(StateQueries.alertsOf(uids)).map(::Alert).filter { it.id != alert.id }
                change { copy(others = others) }
            }
            if (axis != null) launch { logs(firstOf(offline) ?: listOf(uid), axis) }
        }

        private suspend fun atSite(name: String): List<StateDevice> {
            val counts = counts(rows(StateQueries.site(name)))
            val offline =
                if (counts.offline ==
                    0
                ) {
                    emptyList()
                } else {
                    rows(StateQueries.offlineDevices(listOf(name))).map(::StateDevice)
                }
            change { copy(site = counts, offline = offline) }
            // Of so many devices the server gives only some.
            return offline
        }

        /** The devices that stopped in the first minute, when all are known. */
        private fun firstOf(offline: List<StateDevice>): List<String>? {
            if ((around.site?.offline ?: 0) > StateQueries.MOST_DEVICES) return null
            val start = offline.mapNotNull { it.changedAt }.minOrNull() ?: return null
            return offline.filter { it.changedAt?.minute() == start.minute() }.sortedBy { it.name }
                .mapNotNull { it.uid }.take(MOST_LOG_DEVICES)
        }

        private suspend fun logs(uids: List<String>, axis: TimeAxis) {
            val answer = ask(StateQueries.logs(uids, axis)) ?: return
            change { copy(logs = answer.rows, logDevices = uids, hasAllLogs = answer.next == null) }
        }

        private suspend fun rows(query: PartQuery): List<SrqlRow> = ask(query)?.rows.orEmpty()

        /** A series that goes on after the answer would end too early. */
        private suspend fun series(query: PartQuery) = ask(query)?.takeIf { it.next == null }?.rows.orEmpty()

        private suspend fun ask(query: PartQuery): SrqlResult? = try {
            srql.query(query.text, limit = query.limit)
        } catch (e: ApiException) {
            // What the user may not see and the server cannot give has no place on the page.
            if (e !is ApiException.Rejected && e !is ApiException.Forbidden) change { copy(failure = e) }
            null
        }
    }

    private companion object {
        const val MOST_LOG_DEVICES = 5

        /** The checks of the agent count more than those of a sweep. */
        fun replies(rows: List<SrqlRow>): List<Sample> {
            val series = rows.groupBy { it.text("series") }
            return samples(series["icmp_response_time_ns"] ?: series.values.firstOrNull().orEmpty())
        }

        fun samples(rows: List<SrqlRow>): List<Sample> = rows.mapNotNull { row ->
            row.instant("timestamp")?.let { Sample(it, row.number("value")) }
        }.sortedBy { it.at }
    }
}
