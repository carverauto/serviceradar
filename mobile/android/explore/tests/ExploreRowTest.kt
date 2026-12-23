package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.RowView
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** What the user reads of a row, whatever the server left out. */
class ExploreRowTest {
    private fun ExploreList.view(json: String): RowView = row(row(json), FORMATS, NOW).row

    private fun RowView.mark() = value to status

    @Test
    fun aMissingNameIsReplacedByTheNextOne() {
        val devices = ExploreList.DEVICES
        val full = devices.view(
            """{"uid":"sr:1","hostname":"host01.example.com","ip":"192.0.2.10","device_type":"Switch",
                "vendor_name":"","availability_state":"available"}""",
        )
        assertEquals("host01.example.com", full.title)
        assertEquals("192.0.2.10, Switch", full.detail)
        assertEquals("Online" to Severity.OK, full.mark())
        val bare = devices.view("""{"uid":"sr:1","hostname":null,"name":"","ip":"192.0.2.10"}""")
        assertEquals("192.0.2.10", bare.title)
        assertNull("the address is the title already", bare.detail)
        assertEquals("Unknown" to Severity.UNKNOWN, bare.mark())
        for (list in ExploreList.entries - ExploreList.FLOWS) assertEquals("$list", "-", list.view("{}").title)
    }

    @Test
    fun anAlertIsSnoozedOnlyWhileItIsOpenAndTheTimeIsNotOver() {
        fun status(status: String, until: String?) = ExploreList.ALERTS.view(
            """{"title":"Disk full","status":"$status","snooze_until":${until?.let { "\"$it\"" }}}""",
        ).detail
        val later = "2026-06-12T13:00:00Z"
        assertEquals("Snoozed until ${FORMATS.time(Instant.parse(later))}", status("pending", later))
        assertEquals("Snoozed until ${FORMATS.time(Instant.parse(later))}", status("escalated", later))
        assertEquals("Pending", status("pending", "2026-06-12T11:00:00Z"))
        assertEquals("Resolved", status("resolved", later))
        assertEquals("a word of a newer server", "muted", status("muted", null))
    }

    @Test
    fun aLogHasOneSeverityHoweverItIsWritten() {
        fun mark(text: String?, number: Int?) =
            ExploreList.LOGS.view("""{"severity_text":${text?.let { "\"$it\"" }},"severity_number":$number}""").mark()
        assertEquals("Error" to Severity.CRITICAL, mark("SEVERITY_NUMBER_ERROR2", null))
        assertEquals("Warning" to Severity.WARNING, mark("Warning", 9))
        assertEquals("Warning" to Severity.WARNING, mark("WARN", null))
        assertEquals("Warning" to Severity.WARNING, mark(null, 13))
        assertEquals("Error" to Severity.CRITICAL, mark("err", null))
        assertEquals("Notice" to null, mark("notice", 17))
        assertEquals("Info" to null, mark("", 12))
        assertEquals("Fatal" to Severity.CRITICAL, mark(null, 24))
        assertEquals("Unknown" to Severity.UNKNOWN, mark(null, 0))
    }

    @Test
    fun aMessageIsShownByItsFirstLineWithText() {
        assertEquals("connection refused", ExploreList.LOGS.view("""{"body":"\n\n connection refused\nretry"}""").title)
        assertEquals("login", ExploreList.EVENTS.view("""{"message":" ","activity_name":"login"}""").title)
    }

    @Test
    fun aFlowNamesBothEndsAndTheirPorts() {
        val flow = ExploreList.FLOWS.view(
            """{"src_endpoint_ip":"2001:db8::1","src_endpoint_port":443,"dst_endpoint_ip":"192.0.2.10",
                "protocol_name":"TCP","app":"unknown","bytes_total":"1500"}""",
        )
        assertEquals("[2001:db8::1]:443 to 192.0.2.10", flow.title)
        assertEquals("TCP", flow.detail)
        assertEquals("1.5 kB" to null, flow.mark())
    }

    @Test
    fun errorsAndSlownessHaveAMark() {
        val traces = ExploreList.TRACES
        assertEquals("2 errors" to Severity.CRITICAL, traces.view("""{"error_count":2,"span_count":9}""").mark())
        assertEquals("1 span" to null, traces.view("""{"error_count":0,"span_count":1}""").mark())
        val metrics = ExploreList.METRICS
        val slow = metrics.view("""{"http_method":"GET","http_route":"/x","duration_ms":"1500.0","is_slow":true}""")
        assertEquals("GET /x", slow.title)
        assertEquals("1.5 s" to Severity.WARNING, slow.mark())
        assertEquals("250 ms" to null, metrics.view("""{"duration_ms":250,"is_slow":false}""").mark())
    }

    /** One span has several measurements, and both must stay in the list. */
    @Test
    fun measurementsOfASpanHaveDifferentKeys() {
        fun key(json: String) = ExploreList.METRICS.row(row(json), FORMATS, NOW).key
        val keys = listOf("http", "grpc").map { key("""{"span_id":"b1","metric_type":"$it"}""") }
        assertEquals(2, keys.toSet().size)
        assertNull(key("""{"metric_type":"http"}"""))
    }
}
