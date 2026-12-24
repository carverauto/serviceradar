package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.dashboards.view.RowView
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RecordViewTest {
    private fun view(list: ExploreList, json: String) = RecordView.of(list, row(json), FORMATS, NOW)

    private fun List<RowView.Field>.value(label: String) = find { it.label == label }?.value

    @Test
    fun objectsAreJsonInOneOrderAndNothingEmptyIsListed() {
        val view = view(
            ExploreList.EVENTS,
            """{"id":"e-1","message":"login","device":{"uid":"sr:1","ip":["192.0.2.10"]},"actor":{},"metadata":null,
                "observables":[]}""",
        )
        assertEquals("""{"ip":["192.0.2.10"],"uid":"sr:1"}""", view.fields.value("Device"))
        assertEquals(listOf("Message", "Severity", "Device", "Event ID"), view.fields.map { it.label })
    }

    @Test
    fun onlyARealTraceCanBeOpened() {
        fun trace(id: String) = view(ExploreList.LOGS, """{"trace_id":"$id"}""").traceId
        assertEquals("0123456789abcdef0123456789abcdef", trace("0123456789ABCDEF0123456789ABCDEF"))
        // Zeros stand for no trace.
        assertNull(trace("0".repeat(32)))
        assertNull(trace("abc"))
    }

    /** The trace of a row is looked for around it. */
    @Test
    fun aRowSaysWhenItHappened() {
        assertEquals(NOW, view(ExploreList.LOGS, """{"timestamp":"2026-06-12T12:00:00Z"}""").time)
        assertEquals("events have another name for it", NOW, view(ExploreList.EVENTS, """{"time":"$NOW"}""").time)
    }

    @Test
    fun anIdCannotLeadToAnotherPage() {
        val site = checkNotNull(InstallationAddress.parse("https://site01.example.com"))
        assertEquals("https://site01.example.com/logs/l-1", view(ExploreList.LOGS, """{"id":"l-1"}""").page?.on(site))
        assertNull(view(ExploreList.LOGS, """{"id":"../settings"}""").page)
        assertNull("flows have no page", view(ExploreList.FLOWS, """{"id":"f-1"}""").page)
    }

    @Test
    fun aLongTextIsCutBetweenCharacters() {
        assertNull(LongText("x".repeat(4_000)).start)
        assertEquals(4_000, LongText("x".repeat(4_001)).start?.length)
        // The last character that fits is one half of an emoji-sized sign.
        val signs = "x" + "\uD83D\uDE80".repeat(2_500)
        assertEquals("x" + "\uD83D\uDE80".repeat(1_999), LongText(signs).start)
    }
}
