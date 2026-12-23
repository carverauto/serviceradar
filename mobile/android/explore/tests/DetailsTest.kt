package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.device.Traffic
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The sections of devices, interfaces and traces. */
class DetailsTest {
    private fun List<RowView.Field>.value(label: String) = find { it.label == label }?.value

    @Test
    fun aDeviceSaysWhatIsKnownAboutIt() {
        val now = Instant.parse("2026-06-12T12:00:00Z")
        val view = DeviceView.of(
            row(
                """{"uid":"sr:1","name":"Access switch 1","os":{"name":"Example OS","version":"2.1"},
                    "hw_info":{"serial_number":"EXAMPLE-0001"},"discovery_sources":["mapper","sweep"],
                    "is_active":false,"deleted_at":"2026-06-12T11:00:00Z","availability_state":"unavailable",
                    "availability_changed_at":"2026-06-12T11:43:00Z","tags":{"site":"SITE01"}}""",
            ),
            FORMATS,
            now,
        )
        assertEquals("Access switch 1", view.title)
        assertEquals("Offline for 17 min", view.sentence)
        assertEquals("At SITE01", view.place)
        assertEquals("deleted counts more", "This device was deleted.", view.note)
        assertEquals("Example OS 2.1", view.fields.value("Operating system"))
        assertEquals("EXAMPLE-0001", view.fields.value("Serial number"))
        assertEquals("mapper, sweep", view.fields.value("Found by"))
        assertNull(view.fields.value("Vendor"))
        val retired = DeviceView.of(row("""{"uid":"sr:1","is_active":false}"""), FORMATS, now)
        assertEquals("This device is out of service.", retired.note)
        assertEquals("no time is known", "Unknown", retired.sentence)
        assertNull(retired.place)
    }

    /** The server sends a camera as the only column of its row, and the warehouse as the row itself. */
    @Test
    fun aCameraIsReadFromBothForms() {
        val fields = """{"id":"c-1","vendor":"Example Corp","availability_status":"degraded"}"""
        for (json in listOf(fields, """{"payload":$fields}""")) {
            val camera = DeviceView.camera(row(json))
            assertEquals("Example Corp", camera.row.title)
            assertEquals(Severity.WARNING, camera.row.status)
        }
    }

    /** The makers of cameras have words of their own. The server compares them exactly, and so does the filter. */
    @Test
    fun aCameraIsAvailableUnderEachOfItsNames() {
        val words = listOf("available", "online", "active", "healthy", "unavailable", "ONLINE", "offline")
            .associateWith { DeviceView.camera(row("""{"id":"c-1","availability_status":"$it"}""")).row }
            .mapValues { (_, row) -> row.value to row.status }
        val available = "Online" to Severity.OK
        val expected = mapOf(
            "available" to available,
            "online" to available,
            "active" to available,
            "healthy" to available,
            "unavailable" to ("Offline" to Severity.CRITICAL),
            "ONLINE" to ("ONLINE" to Severity.UNKNOWN),
            "offline" to ("Offline" to Severity.CRITICAL),
        )
        assertEquals(expected, words)
    }

    @Test
    fun anInterfaceThatIsOffOnPurposeIsNotDown() {
        fun state(oper: Int, admin: Int) =
            InterfaceView.row(row("""{"if_oper_status":$oper,"if_admin_status":$admin}""")).row.let {
                it.value to
                    it.status
            }
        assertEquals("Up" to Severity.OK, state(1, 1))
        assertEquals("Down" to Severity.CRITICAL, state(2, 1))
        assertEquals("Disabled" to null, state(2, 2))
        assertEquals("Unknown" to Severity.UNKNOWN, state(7, 1))
        fun speed(json: String) = InterfaceView.row(row(json)).row.detail
        assertEquals("10 Gbit/s", speed("""{"speed_bps":"10000000000","if_speed":4294967295}"""))
        assertEquals("100 Mbit/s", speed("""{"speed_bps":0,"if_speed":100000000}"""))
        assertNull(speed("""{"speed_bps":0}"""))
    }

    @Test
    fun trafficTakesTheBestCountersInBitsAndInOrder() {
        fun point(series: String, minute: Int, value: String) =
            row("""{"timestamp":"2026-06-12T12:0$minute:00Z","series":"$series","value":$value}""")
        val rows = listOf(
            point("ifHCInOctets", 2, "250000"),
            point("ifHCInOctets", 1, "null"),
            point("ifHCInOctets", 0, "125000"),
            point("ifInOctets", 0, "999999999"),
            point("network.bytes_sent", 0, "\"125000.0\""),
        )
        assertEquals(
            mapOf(Traffic.IN to listOf("1 Mbit/s", null, "2 Mbit/s"), Traffic.OUT to listOf("1 Mbit/s")),
            Traffic.entries.associateWith { it.samples(rows).map { sample -> sample.value?.let(Traffic::text) } },
        )
    }

    @Test
    fun aPortSaysItsStateItsSpeedAndItsKindInPlainWords() {
        fun port(json: String) = row(json).let { InterfaceView.state(it) to InterfaceView.fields(it, FORMATS).kind() }
        assertEquals(
            "Up, 1 Gbit/s" to "Ethernet",
            port("""{"if_oper_status":1,"speed_bps":1000000000,"if_type_name":"ethernetCsmacd"}"""),
        )
        // No speed is worth anything without a link.
        assertEquals("Down" to "VLAN", port("""{"if_oper_status":2,"speed_bps":10,"if_type_name":"l2vlan"}"""))
        assertEquals("Unknown" to "atmLane", port("""{"if_type_name":"atmLane"}"""))
    }

    private fun List<RowView.Field>.kind() = single { it.label == "Type" }.value

    @Test
    fun spansStandWhereTheyRan() {
        val start = 1_781_265_600_000_000_001
        fun span(name: String, from: Long, to: Long, status: Int) =
            """{"name":"$name","service_name":"api","start_time_unix_nano":${start + from},
                "end_time_unix_nano":"${start + to}","status_code":$status}"""
        val spans = listOf(
            span("whole", 0, 2_000_000_000, 1),
            span("half", 1_000_000_000, 2_000_000_000, 2),
            """{"name":"open","start_time_unix_nano":$start}""",
        )
        val view = checkNotNull(TraceView.of(summary = null, result(spans, next = "more"), FORMATS, NOW))
        assertEquals(listOf(RowView.Bar(0f, 1f), RowView.Bar(0.5f, 1f), null), view.spans.map { it.bar })
        assertEquals(listOf("api, 2 s", "api, 1 s", null), view.spans.map { it.detail })
        assertEquals(listOf(null, Severity.CRITICAL, null), view.spans.map { it.status })
        assertEquals("Showing the first 200 spans.", view.note)
        assertNull("not stored", TraceView.of(summary = null, result(emptyList()), FORMATS, NOW))
    }

    @Test
    fun anyAnswerIsShownByItsColumns() {
        val table = ResultView.row(listOf("site", "devices"), row("""{"site":"SITE01","devices":12}"""), FORMATS)
        assertEquals("SITE01", table.title)
        assertEquals("devices: 12", table.detail)
        val nested = ResultView.row(listOf("payload"), row("""{"payload":{"b":2,"a":"first"}}"""), FORMATS)
        assertEquals("the fields of the only object", "first" to "b: 2", nested.title to nested.detail)
        val points = listOf("a", "b").map { row("""{"timestamp":"2026-06-12T12:00:00Z","series":"$it","value":1}""") }
        assertEquals(2, ResultView.chart("in:timeseries_metrics bucket:5m", points, FORMATS)?.lines?.size)
        assertNull("values that are not buckets", ResultView.chart("in:timeseries_metrics", points, FORMATS))
    }
}
