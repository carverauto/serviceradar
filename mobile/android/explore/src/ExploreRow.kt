package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.dashboards.view.sizeText
import java.time.Instant

/** A row of a list. [key] tells it apart from the others, and is null when the server gave it none. */
class ExploreRow(val key: String?, val source: SrqlRow, write: () -> RowView) {
    /** Written when it is first seen, because a list can be long. */
    val row: RowView by lazy(LazyThreadSafetyMode.NONE, write)
}

/** Reads one row of the list. [now] tells whether a snooze is over. */
fun ExploreList.row(source: SrqlRow, formats: Formats, now: Instant): ExploreRow = ExploreRow(key(source), source) {
    when (this) {
        ExploreList.DEVICES -> device(source)
        ExploreList.ALERTS -> alert(source, formats, now)
        ExploreList.LOGS -> log(source, formats)
        ExploreList.EVENTS -> event(source, formats)
        ExploreList.TRACES -> trace(source, formats)
        ExploreList.METRICS -> metric(source, formats)
        ExploreList.FLOWS -> flow(source, formats)
    }
}

private fun ExploreList.key(source: SrqlRow): String? = when (this) {
    ExploreList.DEVICES -> source.text("uid")

    ExploreList.TRACES -> source.text("trace_id")

    // One span gives several measurements.
    ExploreList.METRICS -> source.text("span_id")?.let { "$it ${source.text("metric_type").orEmpty()}" }

    ExploreList.ALERTS, ExploreList.LOGS, ExploreList.EVENTS, ExploreList.FLOWS -> source.text("id")
}

private fun view(title: String?, details: List<String?>, mark: Mark?) = RowView(
    title = title ?: NO_VALUE,
    detail = details.filterNotNull().joinToString(", ").ifEmpty { null },
    value = mark?.word,
    status = mark?.severity,
)

internal fun SrqlRow.firstOf(vararg names: String): String? = names.firstNotNullOfOrNull { text(it) }

private fun SrqlRow.firstLine(name: String): String? =
    text(name)?.lineSequence()?.map { it.trim() }?.firstOrNull { it.isNotEmpty() }

private fun device(source: SrqlRow): RowView {
    val title = source.firstOf("hostname", "name", "ip", "uid")
    val ip = source.text("ip").takeIf { it != title }
    val details = listOf(ip, source.text("device_type"), source.text("vendor_name"))
    return view(title, details, deviceMark(source.text("availability_state")))
}

internal fun alert(source: SrqlRow, formats: Formats, now: Instant): RowView {
    val status = alertStatus(source.text("status"), source.instant("snooze_until"), formats, now)
    val details = listOf(source.time("triggered_at", formats), status)
    return view(source.text("title"), details, alertMark(source.text("severity")))
}

private fun log(source: SrqlRow, formats: Formats) = view(
    source.firstLine("body") ?: source.text("event_name"),
    listOf(source.time("timestamp", formats), source.firstOf("service_name", "source")),
    logMark(source),
)

private fun event(source: SrqlRow, formats: Formats) = view(
    source.firstLine("message") ?: source.text("activity_name"),
    listOf(source.time("time", formats), source.firstOf("log_provider", "log_name")),
    eventMark(source),
)

private fun trace(source: SrqlRow, formats: Formats) = view(
    source.firstOf("root_span_name", "trace_id"),
    listOf(
        source.time("timestamp", formats),
        source.text("root_service_name"),
        source.number("duration_ms")?.let(::durationText),
    ),
    traceMark(source),
)

private fun metric(source: SrqlRow, formats: Formats): RowView {
    val request = listOf("http_method", "http_route").mapNotNull { source.text(it) }.joinToString(" ")
    val duration = source.number("duration_ms")?.let(::durationText)
    return view(
        request.ifEmpty { source.firstOf("span_name", "metric_type") },
        listOf(source.time("timestamp", formats), source.text("service_name")),
        if (source.isTrue("is_slow")) Mark(duration ?: "Slow", Severity.WARNING) else duration?.let { Mark(it) },
    )
}

private fun flow(source: SrqlRow, formats: Formats) = view(
    listOf("src", "dst").joinToString(" to ") { endpoint(source, it) ?: NO_VALUE },
    listOf(
        source.time("time", formats),
        source.text("protocol_name"),
        source.text("app").takeIf { it != "unknown" },
    ),
    source.number("bytes_total")?.let { Mark(sizeText(it)) },
)
