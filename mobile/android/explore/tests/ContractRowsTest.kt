package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.RowView
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Test

/** What the user reads of real answers. The first row of each has every value, and the second one almost none. */
class ContractRowsTest {
    private fun at(time: String) = FORMATS.dateTime("2026-06-12T$time")

    private fun words(row: RowView) = listOf(row.title, row.detail, row.value, row.status)

    private fun assertRows(name: String, vararg expected: List<Any?>) {
        val list = ExploreList.valueOf(name.uppercase())
        val rows = contract(name).rows.map { list.row(it, FORMATS, NOW) }
        assertEquals(name, expected.toList(), rows.map { words(it.row) })
        assertEquals("$name: each row has its own key", rows.size, rows.map { it.key }.distinct().size)
    }

    @Test
    fun eachListShowsTheWordsOfItsRows() {
        assertRows(
            "devices",
            listOf("host01.example.com", "192.0.2.10, Switch, Example Corp", "Online", Severity.OK),
            listOf("192.0.2.11", null, "Unknown", Severity.UNKNOWN),
        )
        val snoozed = "${at("11:40:00Z")}, Snoozed until ${FORMATS.time(Instant.parse("2026-06-12T13:00:00Z"))}"
        assertRows(
            "alerts",
            listOf("CPU usage is high on host01.example.com", snoozed, "Critical", Severity.CRITICAL),
            listOf("Service check failed", "${at("10:05:00Z")}, Pending", "Warning", Severity.WARNING),
        )
        assertRows(
            "logs",
            listOf("connection refused", "${at("11:59:58Z")}, checkout-api", "Error", Severity.CRITICAL),
            listOf("-", at("11:59:57Z"), "Unknown", Severity.UNKNOWN),
        )
        assertRows(
            "events",
            listOf("Failed login for operator", "${at("11:55:00Z")}, sshd", "High", Severity.CRITICAL),
            listOf("-", at("11:50:00Z"), "Unknown", Severity.UNKNOWN),
        )
        assertRows(
            "traces",
            listOf("POST /checkout", "${at("11:59:00Z")}, checkout-api, 1.25 s", "1 error", Severity.CRITICAL),
            listOf("fedcba9876543210fedcba9876543210", at("11:58:00Z"), "1 span", null),
        )
        assertRows(
            "metrics",
            listOf("POST /checkout", "${at("11:59:00Z")}, checkout-api", "1.25 s", Severity.WARNING),
            listOf("span", at("11:58:00Z"), null, null),
        )
        assertRows(
            "flows",
            listOf("192.0.2.10:51514 to [2001:db8::1]:443", "${at("11:59:00Z")}, TCP, https", "1.25 MB", null),
            listOf("- to -", at("11:58:00Z"), "0 bytes", null),
        )
    }

    @Test
    fun theSectionsOfADeviceShowTheirRows() {
        assertEquals(
            listOf(
                listOf("eth0", "Uplink to SITE01 core, 10 Gbit/s", "Up", Severity.OK),
                listOf("ifindex:4", null, "Unknown", Severity.UNKNOWN),
            ),
            contract("interfaces").rows.map { words(InterfaceView.row(it).row) },
        )
        assertEquals(
            listOf(
                listOf("SITE01 entrance", "Example Corp", "Online", Severity.OK),
                listOf("Example Corp", null, "Unknown", Severity.UNKNOWN),
            ),
            contract("cameras").rows.map { words(DeviceView.camera(it).row) },
        )
        // 125000.5 bytes are a million bits.
        val traffic = MetricChart.traffic("sr:1", index = 3, TimeRange.LAST_24_HOURS)
        assertEquals("1 Mbit/s", traffic.view(contract("series").rows, FORMATS)?.lines?.first()?.latest)
    }

    @Test
    fun aTraceShowsWhenItsSpansRan() {
        val spans = checkNotNull(TraceView.of(contract("traces").rows.first(), contract("spans"), FORMATS, NOW)).spans
        assertEquals(
            listOf(
                listOf("POST /checkout", "checkout-api, 1.25 s", "Error", Severity.CRITICAL),
                listOf("1123456789abcdef", null, null, null),
            ),
            spans.map(::words),
        )
        assertEquals(listOf(RowView.Bar(0f, 1f), null), spans.map { it.bar })
    }

    @Test
    fun aRecordLeadsToItsTraceAndItsDevice() {
        fun record(name: String) =
            RecordView.of(ExploreList.valueOf(name.uppercase()), contract(name).rows.first(), FORMATS, NOW)
        val log = record("logs")
        assertEquals("0123456789abcdef0123456789abcdef", log.traceId)
        assertEquals("connection refused\nwhile calling 192.0.2.20:8443", log.fields.first().value)
        val source = record("events").fields.single { it.label == "Source endpoint" }
        assertEquals("""{"ip":"198.51.100.7","port":51514}""", source.value)
        assertEquals("sr:00000000-0000-4000-8000-0000000000d1", record("flows").deviceUid)
    }
}
