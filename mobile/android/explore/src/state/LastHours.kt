package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.ui.drawing.EventMark
import com.serviceradar.mobile.ui.drawing.Trouble
import java.time.Duration
import java.time.Instant

/** An alert of the last 12 hours, or what the user did about it. */
data class HourLine(
    val at: Instant,
    val alert: Alert,
    val detail: String,
    val mark: EventMark,
    val title: String = alert.title,
)

private const val LAST_HOURS_FAILED = "The last hours could not be loaded."

object LastHours {
    private val LENGTH: Duration = Duration.ofHours(12)

    /** The list ends after so many alerts. */
    private const val MOST_ALERTS = 12

    /** What stands there without a line. The server is asked for what was raised, not for what ended. */
    fun emptyText(state: InstallationState): String =
        if (state.home?.lastAlerts == null) LAST_HOURS_FAILED else "No alert was raised in the last 12 hours."

    /** The newest first. An alert stands where it ended, and an open one where it was raised. */
    fun of(state: InstallationState, formats: Formats, now: Instant): List<HourLine> {
        val me = state.access.email
        val alerts = state.home?.lastAlerts.orEmpty().mapNotNull { line(it, me, formats, now) }
            .filter { it.at.isIn(now) }.sortedByDescending { it.at }.take(MOST_ALERTS)
        val oldest = alerts.lastOrNull()?.at ?: now - LENGTH
        val own = state.home?.lastAlerts.orEmpty().mapNotNull { acknowledged(it, me) }
            .filter { it.at.isIn(now) && (alerts.size < MOST_ALERTS || it.at >= oldest) }
        return (own + alerts).sortedByDescending { it.at }
    }

    private fun Instant.isIn(now: Instant) = Duration.between(this, now) <= LENGTH

    private fun line(alert: Alert, me: String, formats: Formats, now: Instant): HourLine? {
        val raised = alert.triggeredAt ?: return null
        val end = alert.resolvedAt
        if (alert.isResolved && end != null) {
            val over = EventMark.Over(maxOf(Duration.ZERO, Duration.between(raised, end)))
            return HourLine(end, alert, "Resolved after ${lengthText(raised, end)}", over)
        }
        if (!alert.isOpen) return null
        val detail = when {
            alert.isAcknowledged ->
                alert.acknowledgedBy?.let { "Acknowledged by ${if (it == me) "you" else it}" } ?: "Acknowledged"

            alert.isSnoozed(now) -> "Snoozed until ${formats.moment(checkNotNull(alert.snoozeUntil), now)}"

            else -> "Not acknowledged, for ${lengthText(raised, now)}"
        }
        val trouble = if (alert.isCritical) Trouble.CRITICAL else Trouble.WARNING
        val isTrouble = alert.isCritical || alert.severity == Severity.WARNING
        return HourLine(raised, alert, detail, if (isTrouble) EventMark.Open(trouble) else EventMark.Action)
    }

    private fun acknowledged(alert: Alert, me: String): HourLine? {
        val at = alert.acknowledgedAt?.takeIf { alert.acknowledgedBy == me } ?: return null
        val length = alert.triggeredAt?.let { ", after ${lengthText(it, at)}" }.orEmpty()
        return HourLine(at, alert, "${alert.title}$length", EventMark.Action, "You acknowledged an alert")
    }
}
