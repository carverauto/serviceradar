package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.dashboards.view.sizeText
import java.time.Instant

/** Everything there is to say about one row of a list. */
data class RecordView(
    /** The row as its list shows it. */
    val summary: RowView,
    /** Only those with a value. */
    val fields: List<RowView.Field>,
    /** Null when the web interface has no page for it. */
    val page: WebPath? = null,
    val deviceUid: String? = null,
    val traceId: String? = null,
    /** When it happened. */
    val time: Instant? = null,
) {
    companion object {
        /** A log, an event, a metric or a flow. The other lists have screens that ask for more. */
        fun of(list: ExploreList, row: SrqlRow, formats: Formats, now: Instant): RecordView {
            val fields = FieldList(row, formats)
            when (list) {
                ExploreList.LOGS -> fields.addLog()
                ExploreList.EVENTS -> fields.addEvent()
                ExploreList.METRICS -> fields.addMetric()
                ExploreList.FLOWS -> fields.addFlow()
                ExploreList.DEVICES, ExploreList.ALERTS, ExploreList.TRACES -> Unit
            }
            return RecordView(
                list.row(row, formats, now).row,
                fields.all,
                page = when (list) {
                    ExploreList.LOGS -> row.text("id")?.let { WebPath.of("/logs", it) }
                    ExploreList.EVENTS -> row.text("id")?.let { WebPath.of("/events", it) }
                    else -> null
                },
                deviceUid = if (list == ExploreList.FLOWS) row.text("device_uid") else null,
                traceId = if (list == ExploreList.FLOWS) null else row.text("trace_id")?.let(::storedTrace),
                time = row.instant("timestamp") ?: row.instant("time"),
            )
        }

        /** Zeros stand for no trace. */
        private fun storedTrace(id: String): String? =
            id.lowercase().takeIf { TRACE_ID.matches(id) && id.any { digit -> digit != '0' } }
    }
}

/** A text that is too long to show at once has a [start]. Nothing is cut without a button for the rest. */
class LongText(val text: String) {
    val start: String? =
        if (text.length <= LIMIT) {
            null
        } else {
            // A character can take two places.
            text.take(if (text[LIMIT - 1].isHighSurrogate()) LIMIT - 1 else LIMIT)
        }

    private companion object {
        const val LIMIT = 4_000
    }
}

/** The fields of a row that have a value. */
internal class FieldList(private val row: SrqlRow, private val formats: Formats) {
    private val fields = mutableListOf<RowView.Field>()

    val all: List<RowView.Field>
        get() = fields.toList()

    fun add(label: String, value: String?) {
        if (!value.isNullOrEmpty()) fields += RowView.Field(label, value)
    }

    /** Text and numbers as they are, and objects as JSON. */
    fun addField(label: String, name: String) = add(label, row.document(name))

    fun addTime(label: String, name: String) = add(label, row.time(name, formats))

    fun addLog() {
        addField("Message", "body")
        addTime("Time", "timestamp")
        addTime("Observed", "observed_timestamp")
        add("Severity", logMark(row).word)
        addField("Service", "service_name")
        addField("Version", "service_version")
        addField("Source", "source")
        addField("Source address", "source_ip")
        addField("Event", "event_name")
        addField("Scope", "scope_name")
        addField("Attributes", "attributes")
        addField("Resource", "resource_attributes")
        addField("Trace", "trace_id")
        addField("Span", "span_id")
        addField("Log ID", "id")
    }

    fun addEvent() {
        addField("Message", "message")
        addTime("Time", "time")
        add("Severity", eventMark(row).word)
        addField("Activity", "activity_name")
        addField("Status", "status")
        addField("Status detail", "status_detail")
        addField("Log", "log_name")
        addField("Provider", "log_provider")
        addField("Device", "device")
        addField("Actor", "actor")
        addField("Source endpoint", "src_endpoint")
        addField("Destination endpoint", "dst_endpoint")
        addField("Metadata", "metadata")
        addField("Observables", "observables")
        addField("Trace", "trace_id")
        addField("Event ID", "id")
    }

    fun addMetric() {
        addField("Service", "service_name")
        addField("Span", "span_name")
        addField("Kind", "metric_type")
        add("Duration", row.number("duration_ms")?.let(::durationText))
        addField("Slow", "is_slow")
        addField("Route", "http_route")
        addField("Method", "http_method")
        addField("HTTP status", "http_status_code")
        addField("gRPC service", "grpc_service")
        addField("gRPC method", "grpc_method")
        addField("gRPC status", "grpc_status_code")
        addTime("Time", "timestamp")
        addField("Trace", "trace_id")
    }

    fun addFlow() {
        add("Source", endpoint(row, "src"))
        add("Destination", endpoint(row, "dst"))
        addField("Protocol", "protocol_name")
        addField("Application", "app")
        addField("Service", "dst_service_label")
        addField("Direction", "direction_label")
        add("Size", row.number("bytes_total")?.let(::sizeText))
        addField("Packets", "packets_total")
        addTime("Start", "start_time")
        addTime("End", "end_time")
        addField("Seen by", "sampler_address")
        addField("Process", "comm")
        addField("Source AS", "src_as_number")
        addField("Destination AS", "dst_as_number")
        addTime("Time", "time")
    }
}
