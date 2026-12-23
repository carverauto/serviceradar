package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.numberText
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.firstOf
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.logMark
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.ui.drawing.FailureStep
import com.serviceradar.mobile.ui.drawing.Limit
import com.serviceradar.mobile.ui.drawing.Sample
import com.serviceradar.mobile.ui.drawing.ScoreLane
import com.serviceradar.mobile.ui.drawing.TimeScore
import java.time.Duration
import java.time.Instant
import java.time.temporal.ChronoUnit

/** The page of an alert in words. What has no data is null or empty, and the page has no place for it. */
data class AlertPage(
    /** "Critical, at Porto, for 17 min. Escalated at 11:49, not acknowledged." */
    val detail: String,
    /** What was measured on one axis of time. */
    val lanes: List<ScoreLane>,
    val metric: Metric?,
    val device: DeviceLine?,
    /** "12 of 31 devices are offline at Porto" */
    val site: String?,
    val logs: List<LogLine>,
    /** The newest first. */
    val history: List<HistoryLine>,
) {
    data class DeviceLine(val uid: String, val title: String, val detail: String, val isOffline: Boolean)

    data class LogLine(
        val at: String?,
        val word: String,
        val severity: Severity?,
        val source: String?,
        val text: String,
        val row: SrqlRow,
    )

    /** [isUser] for what a person did. */
    data class HistoryLine(val time: String, val text: String, val isRaise: Boolean, val isUser: Boolean)

    /** The measurement of the alert, with its limit. */
    data class Metric(val name: String, val value: String, val samples: List<Sample>, val limit: Limit?) {
        fun text(value: Double): String = metricText(name, value)
    }

    companion object {
        /** The measures on one axis of time. Null when nothing was measured. */
        fun score(alert: Alert, around: AlertAround, lanes: List<ScoreLane>): TimeScore? {
            val axis = around.axis ?: return null
            val failed = failedAt(alert, around) ?: return null
            val earlier = around.others
                .mapNotNull { other -> other.triggeredAt?.let { TimeScore.Earlier(it, other.title) } }
                .filter { it.at < failed }.maxByOrNull { it.at }
            return TimeScore.of(lanes, axis.start, failed, axis.end, earlier)
        }

        /** The device often stopped before its alert was raised. */
        private fun failedAt(alert: Alert, around: AlertAround): Instant? {
            val axis = around.axis ?: return null
            val stopped = around.device?.takeIf { it.isOffline }?.changedAt
            return stopped?.takeIf { it > axis.start && it < axis.end } ?: alert.triggeredAt
        }

        /** The iOS app says the same. [around] is null as long as the user sees only the top. */
        fun of(alert: Alert, around: AlertAround?, me: String, formats: Formats, now: Instant): AlertPage {
            val site = around?.device?.site
            return AlertPage(
                detail = detail(alert, site, me, formats, now),
                lanes = around?.let { lanes(alert, it, formats, now) }.orEmpty(),
                metric = around?.let { metric(alert, it) },
                device = around?.device?.let { deviceLine(it, formats, now) },
                site = around?.site?.takeIf { it.offline > 0 && site != null && !alert.isResolved }
                    ?.let { "${part(it)} devices ${isOrAre(it.offline)} offline at $site" },
                logs = around?.logs.orEmpty().map { logLine(it, formats, now) },
                history = history(alert, me, formats, now),
            )
        }

        private fun detail(alert: Alert, site: String?, me: String, formats: Formats, now: Instant): String {
            val raised = alert.triggeredAt
            val length = when {
                raised == null -> null
                alert.isResolved -> alert.resolvedAt?.let { "open for ${lengthText(raised, it)}" }
                else -> "for ${lengthText(raised, now)}"
            }
            val place = site?.let { "at $it" }
            val start = listOfNotNull(alert.severityWord, place, length).joinToString(", ").replaceFirstChar {
                it.uppercaseChar()
            }
            val escalated = alert.escalatedAt?.takeIf { alert.status == "escalated" && !alert.isSnoozed(now) }
            val end = when {
                alert.isResolved -> "${did(alert.resolvedBy, me, "resolved")} at " +
                    "${alert.resolvedAt?.let { formats.moment(it, now) } ?: return "$start."}."

                escalated != null -> "Escalated at ${formats.moment(escalated, now)}, not acknowledged."

                alert.isOpen -> ownerText(alert, me, formats, now)

                else -> "${alert.statusWord(formats, now)}."
            }
            return sentences(start.ifEmpty { null }?.let { "$it." }, end).orEmpty()
        }

        /** "You resolved it", or "Resolved" when no person did. */
        private fun did(by: String?, me: String, what: String) = when (by) {
            null, "system" -> what.replaceFirstChar { it.uppercaseChar() }
            me -> "You $what it"
            else -> "$by $what it"
        }

        private fun part(counts: DeviceCounts) = "${numberOf(counts.offline)} of ${numberOf(counts.total)}"

        private fun lanes(alert: Alert, around: AlertAround, formats: Formats, now: Instant): List<ScoreLane> {
            val failed = failedAt(alert, around) ?: return emptyList()
            // What is offline now is no part of an alert that is over.
            val device = around.device.takeUnless { alert.isResolved }
            return listOfNotNull(
                replies(around, device?.takeIf { it.isOffline }, formats, now),
                if (alert.isResolved) null else failures(around),
                errors(around, failed),
            )
        }

        /** [offline] is the device while it does not answer. */
        private fun replies(around: AlertAround, offline: StateDevice?, formats: Formats, now: Instant): ScoreLane? {
            val axis = around.axis ?: return null
            val last = around.replies.lastOrNull { it.value != null } ?: return null
            val time = "${short((last.value ?: 0.0) / NANOS_IN_MILLI)} ms"
            val isOld = Duration.between(last.at, axis.end) > axis.bucket.multipliedBy(NEWEST_STEPS)
            val value = when {
                offline != null -> offline.changedAt?.let { "None for ${lengthText(it, now)}" } ?: "None"
                isOld -> "$time at ${formats.point(last.at, now)}"
                else -> time
            }
            return ScoreLane(
                "Reply time",
                value,
                ScoreLane.Values.Replies(around.replies, last.at.takeIf { offline != null }),
                isFault = offline != null,
            )
        }

        /** Without the devices there is a number, but nothing to draw. */
        private fun failures(around: AlertAround): ScoreLane? {
            val counts = around.site?.takeIf { it.offline > 0 } ?: return null
            val site = around.device?.site ?: return null
            val steps = around.offline.takeIf { it.size == counts.offline }.orEmpty()
                .mapNotNull { it.changedAt }.groupingBy { it }.eachCount().map { (at, count) -> FailureStep(at, count) }
            return ScoreLane("Offline at $site", part(counts), ScoreLane.Values.Failures(steps), isFault = true)
        }

        /** [failed] is counted from the start of its minute, because a device and its logs do not have the same clock. */
        private fun errors(around: AlertAround, failed: Instant): ScoreLane? {
            val axis = around.axis ?: return null
            if (!around.hasAllLogs || around.logs.isEmpty()) return null
            val errors = around.logs.filter { logMark(it).severity == Severity.CRITICAL }
                .mapNotNull { it.instant("timestamp") }
            val since = errors.count { it >= failed.truncatedTo(ChronoUnit.MINUTES) }
            // Wide enough to be seen.
            val width = axis.bucket.multipliedBy(
                maxOf(
                    1L,
                    Duration.between(axis.start, axis.end).dividedBy(axis.bucket).let {
                        Math.ceilDiv(it, MOST_BARS)
                    },
                ),
            )
            val places = Duration.between(axis.start, axis.end).dividedBy(width) + 1
            val counts = errors.groupingBy { Duration.between(axis.start, it).dividedBy(width) }.eachCount()
            val steps = (0 until places).map { FailureStep(axis.start + width.multipliedBy(it), counts[it] ?: 0) }
            return ScoreLane(
                "Errors in the logs",
                numberOf(since),
                ScoreLane.Values.Counts(steps, width),
                isFault =
                    since > 0,
            )
        }

        private fun metric(alert: Alert, around: AlertAround): Metric? {
            val name = alert.row.text("metric_name") ?: return null
            val last = around.metric.lastOrNull()?.value ?: return null
            val limit = alert.row.number("threshold_value")?.let { Limit(it, side(alert.row.text("comparison"))) }
            val value = listOfNotNull(
                metricText(name, last),
                limit?.let { "limit ${metricText(name, it.value)}" },
            ).joinToString(", ")
            return Metric(name, value, around.metric, limit)
        }

        private fun side(comparison: String?) = if (comparison?.startsWith("less") == true ||
            comparison?.startsWith("<") == true
        ) {
            Limit.Side.BELOW
        } else {
            Limit.Side.ABOVE
        }

        private fun deviceLine(device: StateDevice, formats: Formats, now: Instant): DeviceLine? {
            val seen = device.row.instant("last_seen_time")?.let { "last seen ${formats.moment(it, now)}" }
            val detail = listOfNotNull(
                device.type,
                device.row.text("ip").takeIf {
                    it != device.name
                },
                seen,
            ).joinToString(", ")
            return device.uid?.let { DeviceLine(it, device.name, detail, device.isOffline) }
        }

        private fun logLine(row: SrqlRow, formats: Formats, now: Instant): LogLine {
            val mark = logMark(row)
            return LogLine(
                row.instant("timestamp")?.let { formats.timeOfLine(it, now) },
                mark.word,
                mark.severity,
                row.firstOf("source", "service_name"),
                row.firstOf("body", "event_name").orEmpty(),
                row,
            )
        }

        private fun history(alert: Alert, me: String, formats: Formats, now: Instant): List<HistoryLine> {
            fun line(at: Instant?, text: String, isRaise: Boolean = false, by: String? = null) =
                at?.let { it to HistoryLine(formats.point(it, now), text, isRaise, by != null && by != "system") }
            val notified = alert.row.number("notification_count")?.toInt() ?: 0
            return listOfNotNull(
                line(alert.resolvedAt, did(alert.resolvedBy, me, "resolved"), by = alert.resolvedBy),
                line(alert.acknowledgedAt, did(alert.acknowledgedBy, me, "acknowledged"), by = alert.acknowledgedBy),
                line(
                    alert.row.instant("last_notification_at").takeIf { notified > 0 },
                    if (notified > 1) "Notified, $notified times in all" else "Notified",
                ),
                line(alert.escalatedAt, "Escalated"),
                line(alert.triggeredAt, "Alert raised", isRaise = true),
            ).sortedByDescending { it.first }.map { it.second }
        }

        private const val MOST_BARS = 40L

        /** The newest average can come so many steps late. */
        private const val NEWEST_STEPS = 3L
        private const val NANOS_IN_MILLI = 1e6
    }
}

private fun short(value: Double) = numberText(Math.round(value * TENTHS) / TENTHS)

private const val TENTHS = 10.0

/** "88%" for a metric whose name says that it is a percentage. */
internal fun metricText(name: String, value: Double): String = short(value) + if (isPercent(name)) "%" else ""

internal fun isPercent(name: String): Boolean = "percent" in name
