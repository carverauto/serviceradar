package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.SrqlApi
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.REFRESH
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.explore.unpacked
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope

/**
 * Asks for the state of the installation. A round fails without the open alerts, or without the number of devices when
 * the user may not see alerts. Every other part is left out when it does not come.
 */
class StateLoader(private val srql: SrqlApi, private val clock: Clock) {
    /** What Home shows, and with it the alerts that are open. */
    suspend fun home(before: InstallationState): InstallationState = coroutineScope {
        val at = clock.instant()
        val access = before.access
        val devices = askIf(access.hasDevices, StateQueries.devices)
        val alerts = askIf(access.hasAlerts, StateQueries.openAlerts)
        val last = askIf(access.hasAlerts, StateQueries.lastAlerts)
        val counted = devices.await()
        val opened = alerts.await()
        val recent = last.await()
        val open = opened.getOrThrow()?.let { OpenAlerts(at, alerts(it), it.next != null) }
        val counts = if (access.hasAlerts) counted.getOrNull() else counted.getOrThrow()
        val round = HomeRound(at, counts?.let { counts(it.rows) }, recent.getOrNull()?.let(::alerts), Outage())
        val state = before.copy(
            home = round,
            open = open,
            alertDevices = emptyMap(),
            failure = null,
            answeredAt = at,
        )
        if (access.hasDevices) withDevices(state, round) else state
    }

    private suspend fun withDevices(state: InstallationState, round: HomeRound): InstallationState = coroutineScope {
        val critical = state.open?.alerts.orEmpty().filter { it.isCritical }
        val hasOutage = round.devices?.offline != 0
        val bySite = async { if (hasOutage) summary(StateQueries.offlineBySite) else emptyList() }
        val alertDevices = async { devicesOf(critical) }
        val isWell = !hasOutage && critical.isEmpty() && round.devices.total > 0
        val byType = async { if (isWell) byType(StateQueries.devicesByType) else emptyMap() }
        val sites = bySite.await().mapNotNull { row ->
            row.text("tags.site")?.takeIf { it != NO_SITE }?.let { it to row.count("devices") }
        }.toMap()
        val next = state.copy(alertDevices = alertDevices.await())
        val outage = if (hasOutage) outage(Scene(next, Outage(bySite = sites), round.at)) else Outage()
        next.copy(home = round.copy(outage = outage, byType = byType.await()))
    }

    /** The devices of the place that Home speaks about, or how many there are. */
    private suspend fun outage(scene: Scene): Outage = coroutineScope {
        val outage = scene.outage
        val places = scene.sites
        val sizes = async { if (places.isEmpty()) emptyMap() else sizes(scene.drawnSites) }
        val whole = when {
            // The sentence is about something else, or about sites that have a line each.
            scene.offline == 0 || scene.speaksForItself || places.size > 1 -> outage

            scene.offline <= StateQueries.MOST_DEVICES ->
                outage.copy(devices = rows(StateQueries.offlineDevices(places)).map(::StateDevice))

            else -> outage.copy(byType = byType(StateQueries.offlineByType(places)))
        }
        whole.copy(sizes = sizes.await())
    }

    /** What the badge and the red bar of the other tabs show. */
    suspend fun badge(before: InstallationState): InstallationState {
        val at = clock.instant()
        val open = ask(StateQueries.openAlerts).let { OpenAlerts(at, alerts(it), it.next != null) }
        return before.copy(open = open, failure = null, answeredAt = at)
    }

    /** What Alerts shows. The open alerts that Home has just asked for are good enough, unless [isPull]. */
    suspend fun alerts(before: InstallationState, isPull: Boolean): InstallationState = coroutineScope {
        val at = clock.instant()
        val known = before.open?.takeIf { !isPull && before.failure == null && Duration.between(it.at, at) < REFRESH }
        val asked = async { attempt { if (known == null) ask(StateQueries.openAlerts) else null } }
        // The number is not worth the list.
        val resolved = async { attempt { ask(StateQueries.resolvedCount).rows.map { it.unpacked() } }.getOrNull() }
        val answer = asked.await()
        val count = resolved.await()
        val open = answer.getOrThrow()?.let { OpenAlerts(at, alerts(it), it.next != null) } ?: checkNotNull(known)
        val severities =
            async { if (open.hasMore) summary(StateQueries.openBySeverity) else emptyList() }
        val critical = open.alerts.filter { it.isCritical && it.needsSomebody(at) }
        val devices = devicesOf(critical, if (known == null) emptySet() else before.alertDevices.keys)
        val bySeverity = severities.await().groupBy({ it.text("severity").orEmpty() }, { it.count("alerts") })
        before.copy(
            open = open,
            // Without a row nothing was resolved.
            tally = AlertTally(
                count?.let {
                    it.firstOrNull()?.count("alerts") ?: 0
                },
                bySeverity.mapValues { it.value.sum() },
            ),
            alertDevices = before.alertDevices + devices,
            failure = null,
            answeredAt = at,
        )
    }

    /** The devices of the critical [alerts] that nobody has, or else of those that somebody has. Not the [known] ones. */
    private suspend fun devicesOf(alerts: List<Alert>, known: Set<String> = emptySet()): Map<String, StateDevice> {
        val now = clock.instant()
        val waiting = alerts.filter { it.needsSomebody(now) }.ifEmpty { alerts }
        val uids = waiting.mapNotNull { it.deviceUid }.distinct()
        // The outage began with the oldest ones.
        val oldest = waiting.sortedBy { it.triggeredAt ?: Instant.MAX }.mapNotNull { it.deviceUid }.distinct()
            .take(StateQueries.MOST_ALERT_DEVICES).toSet() - known
        if (oldest.isEmpty()) return emptyMap()
        return rows(StateQueries.devicesOf(uids.filter { it in oldest })).map(::StateDevice)
            .mapNotNull { device -> device.uid?.let { it to device } }.toMap()
    }

    private suspend fun sizes(sites: List<String>) = summary(StateQueries.devicesBySite(sites))
        .mapNotNull { row -> row.text("tags.site")?.let { it to row.count("devices") } }.toMap()

    private suspend fun byType(query: PartQuery) = summary(query).associate { it.text("type") to it.count("devices") }

    private suspend fun summary(query: PartQuery) = rows(query).map { it.unpacked() }

    /** An answer that does not come leaves out a part of the picture. */
    private suspend fun rows(query: PartQuery): List<SrqlRow> = attempt { ask(query).rows }.getOrDefault(emptyList())

    private suspend fun ask(query: PartQuery): SrqlResult = srql.query(query.text, limit = query.limit)

    private fun CoroutineScope.askIf(isAllowed: Boolean, query: PartQuery): Deferred<Result<SrqlResult?>> =
        async { if (isAllowed) attempt { ask(query) } else Result.success(null) }

    private fun alerts(answer: SrqlResult) = answer.rows.map(::Alert)

    private companion object {
        /** The group of the devices without a site. */
        const val NO_SITE = "Unknown"
    }
}

internal fun SrqlRow.count(name: String): Int = number(name)?.toInt() ?: 0

/** From an answer that counts devices by their availability. */
internal fun counts(rows: List<SrqlRow>): DeviceCounts {
    val counts = rows.map {
        it.unpacked()
    }.groupBy({ it.text("availability") }, { it.count("devices") }).mapValues { it.value.sum() }
    val online = counts["available"] ?: 0
    val offline = counts["unavailable"] ?: 0
    return DeviceCounts(online, offline, counts.values.sum() - online - offline)
}
