package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.explore.Alert
import java.time.Instant

enum class AlertSegment { OPEN, SNOOZED, RESOLVED }

/** The first page of Alerts: who has which open alert. */
data class AlertsOverview(
    /** The segments that there are, in their order. */
    val titles: Map<AlertSegment, String>,
    /** The numbers of the server, such as "Critical 12". Empty when the app has all alerts and can count itself. */
    val counts: List<Count>,
    /** The critical alerts that nobody has. */
    val band: List<AlertBand>,
    /** The button of the band. Null when there is nothing to take, or the user may not. */
    val button: HomeButton.Acknowledge?,
    val open: List<Group>,
    val snoozed: List<Group>,
    /** The server has more open alerts than these. */
    val hasMore: Boolean,
) {
    data class Group(val title: String, val alerts: List<Alert>)

    data class Count(val severity: String, val count: Int)

    companion object {
        /** The red band has room for no more. */
        private const val MOST_IN_BAND = 3
        private val SEVERITIES = listOf(
            "Critical" to listOf("emergency", "critical"),
            "Warning" to listOf("warning"),
            "Info" to listOf("info"),
        )

        /** Null before the first answer. */
        fun of(state: InstallationState, now: Instant): AlertsOverview? {
            val answer = state.open ?: return null
            val (snoozed, open) = answer.alerts.partition { it.isSnoozed(now) }
            val critical = state.unownedCritical(now)
            val band = critical.take(MOST_IN_BAND)
            val waiting = open.filter { it.needsSomebody(now) }
            val further = critical.drop(MOST_IN_BAND)
            val (mine, others) = open.filter { it.isAcknowledged }.partition { it.acknowledgedBy == state.access.email }
            val more = if (answer.hasMore) "+" else ""
            val resolved = state.tally?.resolved
            return AlertsOverview(
                titles = listOfNotNull(
                    AlertSegment.OPEN to "Open ${open.size}$more",
                    (AlertSegment.SNOOZED to if (answer.hasMore) "Snoozed" else "Snoozed ${snoozed.size}")
                        .takeIf { hasSnooze(answer.alerts) },
                    AlertSegment.RESOLVED to listOfNotNull("Resolved", resolved?.let(::numberOf)).joinToString(" "),
                ).toMap(),
                counts = if (answer.hasMore) counts(state.tally) else emptyList(),
                band = band.map { state.band(it, now) },
                button = HomeButton.Acknowledge(critical, state.hasMoreCritical)
                    .takeIf { critical.isNotEmpty() && state.access.canChangeAlerts },
                open = listOf(
                    Group(
                        if (band.isEmpty()) "Not acknowledged" else "Also not acknowledged",
                        further + (waiting - critical.toSet()),
                    ),
                    Group("Acknowledged by you", mine),
                    Group("Acknowledged by others", others),
                ).filter { it.alerts.isNotEmpty() },
                snoozed = listOf(Group("Snoozed", snoozed)).filter { it.alerts.isNotEmpty() },
                hasMore = answer.hasMore,
            )
        }

        /** An older server does not say it in its rows, and what is snoozed looks open there. */
        private fun hasSnooze(alerts: List<Alert>) = alerts.isEmpty() || alerts.any { "snooze_until" in it.row }

        private fun counts(tally: AlertTally?) = SEVERITIES.map { (word, names) ->
            Count(word, names.sumOf { tally?.bySeverity?.get(it) ?: 0 })
        }.filter { it.count > 0 }
    }
}
