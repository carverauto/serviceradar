package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView
import java.time.Instant

/** What a trace is made of. */
object TraceQueries {
    fun summary(id: String) = PartQuery("in:otel_trace_summaries trace_id:${SrqlText.quoted(id)} time:last_7d", 1)

    /** Around the time of the [summary], because the server reads less then. */
    fun spans(id: String, summary: SrqlRow?): PartQuery {
        val at = summary?.instant("timestamp")?.epochSecond?.let(Instant::ofEpochSecond)
        val time = if (at == null) "last_7d" else "[${at.minusSeconds(HOUR)},${at.plusSeconds(HOUR)}]"
        val query = "in:otel_traces trace_id:${SrqlText.quoted(id)} time:$time sort:start_time_unix_nano:asc"
        return PartQuery(query, MAX_SPANS)
    }

    fun logs(id: String): String = ExploreQuery(ExploreList.LOGS, Scope.trace(id), time = TimeRange.LAST_7_DAYS).text

    internal const val MAX_SPANS = 200
    private const val HOUR = 3_600L
}

/** A trace: what is known about all of it, and its spans in the order they started. */
data class TraceView(
    /** All of the trace. Null when only its spans are stored. */
    val summary: RowView?,
    val spans: List<RowView>,
    /** What is missing below the spans. */
    val note: String?,
) {
    companion object {
        fun page(id: String): WebPath? = WebPath.of("/observability/traces", id)

        /** Null when neither the [summary] nor a span is stored. */
        fun of(summary: SrqlRow?, result: SrqlResult, formats: Formats, now: Instant): TraceView? {
            if (summary == null && result.rows.isEmpty()) return null
            return TraceView(
                summary = summary?.let {
                    ExploreList.TRACES.row(it, formats, now).row.copy(fields = header(it, formats))
                },
                spans = spans(result.rows, formats),
                note = "Showing the first ${TraceQueries.MAX_SPANS} spans.".takeIf { result.next != null },
            )
        }

        private fun header(summary: SrqlRow, formats: Formats): List<RowView.Field> {
            val fields = FieldList(summary, formats)
            fields.addTime("Time", "timestamp")
            fields.addField("Service", "root_service_name")
            fields.add("Duration", summary.number("duration_ms")?.let(::durationText))
            fields.addField("Spans", "span_count")
            fields.addField("Errors", "error_count")
            fields.addField("Status", "status_message")
            fields.addField("Trace ID", "trace_id")
            return fields.all
        }

        private fun spans(rows: List<SrqlRow>, formats: Formats): List<RowView> {
            val times = rows.map { SpanTime(it.long("start_time_unix_nano"), it.long("end_time_unix_nano")) }
            val first = times.mapNotNull { it.start }.minOrNull() ?: 0
            val last = times.mapNotNull { it.end }.maxOrNull() ?: 0
            return rows.zip(times) { row, time ->
                val fields = FieldList(row, formats)
                fields.addField("Span", "span_id")
                fields.addField("Parent span", "parent_span_id")
                fields.addField("Kind", "kind")
                fields.addField("Status", "status_message")
                fields.addField("Attributes", "attributes")
                val duration = time.nanos?.let { durationText(it / 1e6) }
                val isError = row.long("status_code") == ERROR
                RowView(
                    title = row.firstOf("name", "span_id") ?: NO_VALUE,
                    detail = listOfNotNull(row.text("service_name"), duration).joinToString(", ").ifEmpty { null },
                    value = "Error".takeIf { isError },
                    status = Severity.CRITICAL.takeIf { isError },
                    bar = time.bar(first, last),
                    fields = fields.all,
                )
            }
        }

        private const val ERROR = 2L
    }
}

/** When a span started and ended, in nanoseconds. A Double cannot hold these, but it can hold how far they are apart. */
private class SpanTime(val start: Long?, val end: Long?) {
    val nanos: Double?
        get() = if (start == null || end == null || end < start) null else distance(start, end)

    /** The place between the [first] start and the [last] end of the trace. */
    fun bar(first: Long, last: Long): RowView.Bar? {
        val whole = distance(first, last)
        if (nanos == null || start == null || end == null || whole <= 0) return null
        fun place(at: Long) = (distance(first, at) / whole).coerceIn(0.0, 1.0).toFloat()
        return RowView.Bar(place(start), place(end))
    }

    private companion object {
        /** Two times of a broken clock can be further apart than a Long can say. */
        fun distance(from: Long, to: Long): Double = (to.toBigInteger() - from.toBigInteger()).toDouble()
    }
}
