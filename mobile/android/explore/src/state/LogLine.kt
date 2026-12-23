package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.firstOf
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.logMark
import java.time.Instant

/** A line of the logs on the page of an alert or of a device. */
data class LogLine(
    val at: String?,
    val word: String,
    val severity: Severity?,
    val source: String?,
    val text: String,
    val row: SrqlRow,
) {
    companion object {
        fun of(row: SrqlRow, formats: Formats, now: Instant): LogLine {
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
    }
}
