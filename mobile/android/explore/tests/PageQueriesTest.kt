package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DevicesQueries
import com.serviceradar.mobile.explore.device.DevicesSegment
import com.serviceradar.mobile.explore.device.Measure
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.state.StateQueries
import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Test

class PageQueriesTest {
    /** The server parses and runs each of these texts in its own tests. */
    @Test
    fun theAppWritesTheQueriesOfTheContract() {
        val file = File(checkNotNull(System.getenv("QUERIES"))).resolveSibling("page_queries.json")
        // Those of the cameras are in the tests of the cameras.
        val contract = Json.parseToJsonElement(file.readText()).jsonArray.map { it.jsonObject }
            .associate { it.getValue("id").jsonPrimitive.content to it.getValue("text").jsonPrimitive.content }
            .filterKeys { !it.startsWith("cameras_") }
        val uid = "sr:00000000-0000-4000-8000-0000000000d1"
        val device = DeviceQueries(uid)
        val offline = """{"availability_state":"unavailable","availability_changed_at":"2026-06-12T11:43:20Z"}"""
        val failure = checkNotNull(DevicePage.axis(row(offline), NOW))
        val measures = Measure.Source.entries.flatMap { source ->
            val name = if (source == Measure.Source.REPLIES) "device_reply_time" else "device_agent_measures"
            TimeRange.entries.map { "${name}_${it.code}" to device.measures(source, it).text }
        }
        val queries = measures.toMap() + mapOf(
            "devices_by_site" to DevicesQueries.bySite.text,
            "devices_offline_newest" to DevicesQueries.list(DevicesSegment.OFFLINE, null),
            "devices_offline_newest_of_site" to DevicesQueries.list(DevicesSegment.OFFLINE, "SITE01"),
            "devices_online" to DevicesQueries.list(DevicesSegment.ONLINE, null),
            "devices_online_of_site" to DevicesQueries.list(DevicesSegment.ONLINE, "SITE01"),
            "devices_all" to DevicesQueries.list(DevicesSegment.ALL, null),
            "devices_of_site" to DevicesQueries.list(DevicesSegment.ALL, "SITE01"),
            "device_history" to device.changes.text,
            "device_alerts" to device.openAlerts.text,
            "device_last_replies" to StateQueries.replyTime(uid, failure).text,
            "device_last_logs" to device.lastLogs(failure).text,
            "device_ports" to device.interfaces.text,
            "ports_up" to device.ports(PortChoice.UP).text,
            "ports_not_up" to device.ports(PortChoice.DOWN).text,
            "ports_all" to device.ports(PortChoice.ALL).text,
            "ports_load_in" to device.received.text,
            "ports_load_out" to device.sent.text,
            "ports_errors" to device.errors.text,
        )
        assertEquals(contract, queries)
    }
}
