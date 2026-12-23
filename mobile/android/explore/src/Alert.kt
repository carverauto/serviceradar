package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import java.time.Instant

/** An alert, from a query or from the answer to a change of it. Both have the same names. */
data class Alert(val row: SrqlRow) {
    val id: String?
        get() = row.text("id")

    val title: String
        get() = row.text("title") ?: NO_VALUE

    val status: String?
        get() = row.text("status")

    /** "Critical", or null when the server does not say it. */
    val severityWord: String?
        get() = row.text("severity")?.let { alertMark(it).word }

    val severity: Severity?
        get() = alertMark(row.text("severity")).severity

    /** Somebody has to look at it now. */
    val isCritical: Boolean
        get() = severity == Severity.CRITICAL

    val deviceUid: String?
        get() = row.text("device_uid")

    val triggeredAt: Instant?
        get() = row.instant("triggered_at")

    val escalatedAt: Instant?
        get() = row.instant("escalated_at")

    val acknowledgedAt: Instant?
        get() = row.instant("acknowledged_at")

    /** An email address. */
    val acknowledgedBy: String?
        get() = row.text("acknowledged_by")

    val resolvedAt: Instant?
        get() = row.instant("resolved_at")

    /** An email address, or "system". */
    val resolvedBy: String?
        get() = row.text("resolved_by")

    val snoozeUntil: Instant?
        get() = row.instant("snooze_until")

    val isAcknowledged: Boolean
        get() = status == "acknowledged"

    val isResolved: Boolean
        get() = status == "resolved"

    /** Not over yet, whoever has it. */
    val isOpen: Boolean
        get() = isAcknowledged || status in OPEN_STATES

    fun isSnoozed(now: Instant): Boolean = isSnoozed(status, snoozeUntil, now)

    /** Nobody has acknowledged or snoozed it. */
    fun needsSomebody(now: Instant): Boolean = status in OPEN_STATES && !isSnoozed(now)

    /** The buttons to show, for a user who may use them. The first ones are used most. */
    fun actions(now: Instant): List<AlertAction.Kind> = when {
        isSnoozed(now) -> listOf(
            AlertAction.Kind.UNSNOOZE,
            AlertAction.Kind.RESOLVE,
            AlertAction.Kind.ACKNOWLEDGE,
            AlertAction.Kind.SNOOZE,
        )

        status in OPEN_STATES ->
            listOf(AlertAction.Kind.ACKNOWLEDGE, AlertAction.Kind.SNOOZE, AlertAction.Kind.RESOLVE)

        isAcknowledged -> listOf(AlertAction.Kind.RESOLVE)

        else -> emptyList()
    }

    internal fun statusWord(formats: Formats, now: Instant): String =
        alertStatus(status, row.instant("snooze_until"), formats, now)

    /** The [row] of a list with what is known now, when it is about this alert. */
    fun mergedInto(row: SrqlRow): SrqlRow = if (row["id"] == this.row["id"]) row + this.row else row

    /** Everything there is to say about it below its title. */
    fun details(formats: Formats, now: Instant): RecordView {
        val fields = FieldList(row, formats)
        fields.addField("Description", "description")
        fields.addTime("Triggered", "triggered_at")
        fields.addField("Metric", "metric_name")
        fields.addField("Value", "metric_value")
        val threshold = row.text("threshold_value")
        fields.add("Threshold", threshold?.let { listOfNotNull(row.text("comparison"), it).joinToString(" ") })
        fields.addField("Source", "source_type")
        fields.addField("Agent", "agent_uid")
        fields.addTime("Escalated", "escalated_at")
        fields.addField("Reason", "escalation_reason")
        fields.add("Acknowledged", person("acknowledged", formats))
        fields.add("Resolved", person("resolved", formats))
        fields.addField("Note", "resolution_note")
        fields.addField("Alert ID", "id")
        return RecordView(
            alert(row, formats, now),
            fields.all,
            page = id?.let { WebPath.of("/alerts", it) },
            deviceUid = row.text("device_uid"),
        )
    }

    /** Who did it and when, as in "by operator@example.com, 04.05.2026, 12:20". Null when neither is known. */
    internal fun person(action: String, formats: Formats): String? =
        listOfNotNull(row.text("${action}_by")?.let { "by $it" }, row.time("${action}_at", formats))
            .joinToString(", ").ifEmpty { null }
}
