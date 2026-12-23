package com.serviceradar.mobile.explore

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

    private fun isSnoozed(now: Instant) = isSnoozed(status, row.instant("snooze_until"), now)

    /** The buttons to show, for a user who may use them. */
    fun actions(now: Instant): List<AlertAction.Kind> = when (status) {
        in OPEN_STATES ->
            listOf(AlertAction.Kind.ACKNOWLEDGE, AlertAction.Kind.SNOOZE, AlertAction.Kind.RESOLVE) +
                listOfNotNull(AlertAction.Kind.UNSNOOZE.takeIf { isSnoozed(now) })

        "acknowledged" -> listOf(AlertAction.Kind.RESOLVE)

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
