package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.explore.device.Measure
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.device.bucket
import com.serviceradar.mobile.explore.device.placeText
import com.serviceradar.mobile.explore.state.StateQueries
import com.serviceradar.mobile.explore.state.TimeAxis
import com.serviceradar.mobile.explore.state.lengthText
import com.serviceradar.mobile.explore.state.stepText
import java.time.Instant

/** A question for one section of a screen. */
data class PartQuery(val text: String, val limit: Int)

/** What the app asks about the device with this [uid]. `contracts/mobile/page_queries.json` has the same texts. */
class DeviceQueries(private val uid: String) {
    private val quoted = SrqlText.quoted(uid)
    private val metrics = "in:timeseries_metrics device_id:$quoted"

    /** Also for a device that the lists leave out. */
    val identity =
        PartQuery("in:devices uid:$quoted include_deleted:true include_inactive:true include_retired:true", 1)
    val changes = limited("in:device_availability_history device_uid:$quoted time:last_7d sort:changed_at:desc", 100)
    val openAlerts = StateQueries.alertsOf(listOf(uid))

    /** The first ones. A device can have more, which come with [ports]. */
    val interfaces = limited(ports(PortChoice.ALL).text, MOST_INTERFACES)
    val received = rates("\"ifHCInOctets\",\"ifInOctets\"", "last_30m", "15m")
    val sent = rates("\"ifHCOutOctets\",\"ifOutOctets\"", "last_30m", "15m")
    val errors = rates("\"ifInErrors\",\"ifOutErrors\"", "last_1h", "1h")
    val cameras = PartQuery("in:camera_sources device_uid:$quoted sort:display_name:asc", 20)

    /** Page by page. */
    fun ports(choice: PortChoice) =
        PartQuery("in:interfaces device_id:$quoted latest:true${choice.filter} sort:if_index:asc", MOST_INTERFACES)

    /** The last lines of the time of [axis]. */
    fun lastLogs(axis: TimeAxis) = limited(StateQueries.logsList(listOf(uid), axis), 5)

    fun measures(source: Measure.Source, range: TimeRange): PartQuery {
        val names = when (source) {
            Measure.Source.REPLIES -> "metric_name:(\"icmp_response_time_ns\",\"sweep.host.icmp_response_time_ns\")"

            Measure.Source.AGENT ->
                "metric_type:(\"sysmon.cpu\",\"sysmon.memory\",\"sysmon.disk\") " +
                    "metric_name:(\"cpu.usage_percent\",\"memory.used_percent\",\"disk.used_percent\")"
        }
        return PartQuery(
            "$metrics $names time:${range.code} bucket:${stepText(range.bucket)} agg:avg series:metric_name " +
                "sort:timestamp:desc",
            MOST_POINTS,
        )
    }

    fun allAlerts(): String = ExploreQuery(
        ExploreList.ALERTS,
        Scope.device(ExploreList.ALERTS, uid, emptyList()),
        choices = emptyMap(),
        time = TimeRange.LAST_30_DAYS,
    ).text

    /** The logs, events or flows of the device. The [identity] row knows its other names. */
    fun list(list: ExploreList, identity: SrqlRow?): String {
        val names = listOfNotNull(identity?.text("hostname"), identity?.text("ip"))
        return ExploreQuery(list, Scope.device(list, uid, names)).text
    }

    private fun rates(names: String, time: String, step: String) = PartQuery(
        "$metrics metric_name:($names) time:$time bucket:$step agg:rate series:if_index sort:timestamp:desc",
        MOST_POINTS,
    )

    private fun limited(text: String, limit: Int) = PartQuery("$text limit:$limit", limit)

    companion object {
        const val MOST_INTERFACES = 200

        /** The server gives no more at once. The newest ones come first. */
        private const val MOST_POINTS = 500
    }
}

/** What is known about a device. */
data class DeviceView(
    val title: String,
    val state: DeviceState,
    /** "Offline for 17 min" */
    val sentence: String,
    /** "Switch at SITE01" */
    val place: String?,
    /** What the user must know first, such as that the device was deleted. */
    val note: String?,
    val fields: List<RowView.Field>,
) {
    companion object {
        fun page(uid: String): WebPath? = WebPath.of("/devices", uid)

        fun title(row: SrqlRow): String = row.firstOf("hostname", "name", "ip", "uid") ?: NO_VALUE

        fun of(row: SrqlRow, formats: Formats, now: Instant): DeviceView {
            val fields = FieldList(row, formats)
            fields.addField("Name", "name")
            fields.addField("Hostname", "hostname")
            fields.addField("IP address", "ip")
            fields.addField("MAC address", "mac")
            fields.addField("Type", "device_type")
            fields.addField("Vendor", "vendor_name")
            fields.addField("Model", "model")
            val system = row.nested("os")
            fields.add("Operating system", listOf("name", "version").mapNotNull { system.text(it) }.joinToString(" "))
            fields.add("Serial number", row.nested("hw_info").text("serial_number"))
            fields.addTime("First seen", "first_seen_time")
            fields.addTime("Last seen", "last_seen_time")
            fields.add("Found by", row.joined("discovery_sources"))
            fields.addField("Agent", "agent_id")
            fields.addField("Device ID", "uid")
            val state = DeviceState.of(row)
            return DeviceView(
                title = title(row),
                state = state,
                sentence = state.word +
                    row.instant("availability_changed_at")?.let { " for ${lengthText(it, now)}" }.orEmpty(),
                place = placeText(row),
                note = when {
                    row.text("deleted_at") != null -> "This device was deleted."
                    row.isFalse("is_active") -> "This device is out of service."
                    else -> null
                },
                fields = fields.all,
            )
        }

        fun camera(row: SrqlRow): Camera {
            val fields = row.unpacked()
            val mark = cameraMark(fields.text("availability_status"))
            return Camera(
                RowView(
                    fields.firstOf("display_name", "vendor") ?: NO_VALUE,
                    fields.text("vendor").takeIf { fields.text("display_name") != null },
                    mark.word,
                    status = mark.severity,
                ),
                fields.text("id")?.let { WebPath.of("/cameras", it) },
            )
        }
    }

    data class Camera(val row: RowView, val page: WebPath?)
}
