package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView

/** A question for one section of a screen. */
data class PartQuery(val text: String, val limit: Int)

/** What the app asks about the device with this [uid]. */
class DeviceQueries(private val uid: String) {
    private val quoted = SrqlText.quoted(uid)

    /** Also for a device that the lists leave out. */
    val identity =
        PartQuery("in:devices uid:$quoted include_deleted:true include_inactive:true include_retired:true", 1)
    val changes =
        PartQuery("in:device_availability_history device_uid:$quoted time:last_7d sort:changed_at:desc", 20)
    val openAlerts = PartQuery(
        "in:alerts device_uid:$quoted status:(pending,escalated) time:last_30d sort:triggered_at:desc,id:desc",
        5,
    )
    val interfaces = PartQuery("in:interfaces device_id:$quoted latest:true sort:if_name:asc", 100)
    val cameras = PartQuery("in:camera_sources device_uid:$quoted sort:display_name:asc", 20)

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
}

/** What is known about a device. */
data class DeviceView(
    val title: String,
    /** Whether it is available, and since when. */
    val state: RowView,
    /** What the user must know first, such as that the device was deleted. */
    val note: String?,
    val fields: List<RowView.Field>,
) {
    companion object {
        fun page(uid: String): WebPath? = WebPath.of("/devices", uid)

        fun of(row: SrqlRow, formats: Formats): DeviceView {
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
            val mark = deviceMark(row.text("availability_state"))
            return DeviceView(
                title = row.firstOf("hostname", "name", "ip", "uid") ?: NO_VALUE,
                state = RowView(
                    row.time("availability_changed_at", formats)?.let { "Since $it" } ?: "Now",
                    value = mark.word,
                    status = mark.severity,
                ),
                note = when {
                    row.text("deleted_at") != null -> "This device was deleted."
                    row.isFalse("is_active") -> "This device is out of service."
                    else -> null
                },
                fields = fields.all,
            )
        }

        fun change(row: SrqlRow, formats: Formats): RowView {
            val (from, to) = listOf("from_state", "to_state").map { deviceMark(row.text(it)).word }
            return RowView("$from to $to", row.time("changed_at", formats))
        }

        /** The answer has one column, which holds the camera. */
        fun camera(row: SrqlRow): Camera {
            val fields = row.nested("payload").ifEmpty { row }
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
