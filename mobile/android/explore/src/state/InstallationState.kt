package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.firstOf
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.nested
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.explore.unpacked
import java.time.Duration
import java.time.Instant

/** What the user may see and do. [email] is theirs. */
data class StateAccess(
    val hasDevices: Boolean = false,
    val hasAlerts: Boolean = false,
    val canChangeAlerts: Boolean = false,
    val email: String = "",
)

/** A device as an outage knows it. */
data class StateDevice(val row: SrqlRow) {
    val uid: String?
        get() = row.text("uid")

    val name: String
        get() = row.firstOf("name", "hostname", "ip", "uid").orEmpty()

    val type: String?
        get() = row.text("type")

    /** Null when the device has no site. */
    val site: String?
        get() = row.nested("tags").text("site")

    val isOffline: Boolean
        get() = row.text("availability_state") == "unavailable"

    val isOnline: Boolean
        get() = row.text("availability_state") == "available"

    /** Since when it is offline or online. */
    val changedAt: Instant?
        get() = row.instant("availability_changed_at")
}

data class DeviceCounts(val online: Int, val offline: Int, val unknown: Int) {
    val total: Int = online + offline + unknown

    companion object {
        /** From an answer that counts devices by their availability. */
        fun of(rows: List<SrqlRow>): DeviceCounts {
            val counts = rows.map { it.unpacked() }.groupBy({ it.text("availability") }, { it.count("devices") })
                .mapValues { it.value.sum() }
            val online = counts["available"] ?: 0
            val offline = counts["unavailable"] ?: 0
            return DeviceCounts(online, offline, counts.values.sum() - online - offline)
        }
    }
}

/** The open alerts, the most severe first. [hasMore] when the server has more than these. */
data class OpenAlerts(val at: Instant, val alerts: List<Alert>, val hasMore: Boolean)

/** The number of alerts of a severity or of a status. [resolved] is null when it is not known. */
data class AlertTally(val resolved: Int?, val bySeverity: Map<String, Int> = emptyMap())

/**
 * The devices that are offline. [bySite] is in the order of the server and has no site without a name. Of the place
 * that Home speaks about there are either the [devices] or, when they are too many, their number [byType].
 */
data class Outage(
    val bySite: Map<String, Int> = emptyMap(),
    val devices: List<StateDevice> = emptyList(),
    val byType: Map<String?, Int> = emptyMap(),
    val sizes: Map<String, Int> = emptyMap(),
)

/**
 * What Home shows. [devices] is null when the user may not see them or they could not be counted, and [lastAlerts] when
 * the server did not answer. [byType] has all devices, and only when nothing is broken.
 */
data class HomeRound(
    val at: Instant,
    val devices: DeviceCounts?,
    val lastAlerts: List<Alert>?,
    val outage: Outage,
    val byType: Map<String?, Int> = emptyMap(),
)

/** What is known about the installation. Home, Alerts, the badge and the red bar share it. */
data class InstallationState(
    val access: StateAccess,
    val home: HomeRound? = null,
    val open: OpenAlerts? = null,
    val tally: AlertTally? = null,
    /** Devices that critical alerts are about, by their ID. */
    val alertDevices: Map<String, StateDevice> = emptyMap(),
    val isAsking: Boolean = false,
    /** Why the last round brought nothing. */
    val failure: ApiException? = null,
    /** The last time the server answered a round, also one that was not for Home. */
    val answeredAt: Instant? = null,
) {
    /** The server has more critical alerts than the app. The older ones are missing then. */
    val hasMoreCritical: Boolean
        get() = open?.hasMore == true && open.alerts.lastOrNull()?.let { it.isCritical && !it.isAcknowledged } == true

    /** The alerts are too old to be shown as the state of now. */
    fun areAlertsOld(now: Instant): Boolean = failure != null || isOld(open?.at, now)

    fun isHomeOld(now: Instant): Boolean = failure != null || isOld(home?.at, now)

    private fun isOld(at: Instant?, now: Instant) = at != null && Duration.between(at, now) > OLD

    /** The critical alerts that somebody has to take, the oldest first. */
    fun unownedCritical(now: Instant): List<Alert> =
        open?.alerts.orEmpty().filter { it.isCritical && it.needsSomebody(now) }.sortedBy { it.triggeredAt }

    /** With what the server answered to a change of an alert. */
    fun with(changed: Alert): InstallationState {
        fun List<Alert>.changed() = map { if (it.id == changed.id) Alert(changed.mergedInto(it.row)) else it }
        val before = open?.alerts.orEmpty()
        val isNew = changed.isResolved && before.any { it.id == changed.id }
        return copy(
            home = home?.copy(lastAlerts = home.lastAlerts?.changed()),
            open = open?.copy(alerts = before.changed().filter { it.isOpen }),
            tally = if (isNew) tally?.copy(resolved = tally.resolved?.plus(1)) else tally,
        )
    }

    /** The text on the tab Alerts. */
    fun badge(now: Instant): String? {
        val open = open?.takeUnless { areAlertsOld(now) } ?: return null
        val count = open.alerts.count { it.needsSomebody(now) }
        return when {
            count == 0 -> null
            count > MOST_COUNTED -> "$MOST_COUNTED+"
            open.hasMore -> "$count+"
            else -> "$count"
        }
    }

    /** The alert of the red bar on the other tabs. */
    fun redBar(now: Instant): AlertBand? =
        if (areAlertsOld(now)) null else unownedCritical(now).firstOrNull()?.let { band(it, now) }

    internal fun band(alert: Alert, now: Instant): AlertBand {
        val device = alertDevices[alert.deviceUid]
        val length = alert.triggeredAt?.let { lengthText(it, now) }
        return AlertBand(alert, device?.site, length, device?.takeIf { it.isOffline }?.changedAt)
    }

    companion object {
        /** After this the state is not the one of now any more. */
        val OLD: Duration = Duration.ofMinutes(10)
        private const val MOST_COUNTED = 99
    }
}

/** A critical alert that nobody has. [offlineSince] is when its device stopped to answer. */
data class AlertBand(
    val alert: Alert,
    private val site: String?,
    private val length: String?,
    val offlineSince: Instant? = null,
) {
    /** "At Porto, for 17 min" */
    val detail: String
        get() = capitalized(site?.let { "at $it" }, length?.let { "for $it" })

    /** "17 min, not acknowledged" */
    val shortDetail: String
        get() = capitalized(length, "not acknowledged")

    private fun capitalized(vararg parts: String?) =
        listOfNotNull(*parts).joinToString(", ").replaceFirstChar { it.uppercaseChar() }
}
