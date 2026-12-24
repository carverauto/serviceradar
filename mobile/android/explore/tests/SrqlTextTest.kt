package com.serviceradar.mobile.explore

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The app must find in a query what the server finds in it. */
class SrqlTextTest {
    @Test
    fun whiteSpaceInQuotesAndBracketsDoesNotSplit() {
        assertEquals(
            listOf("in:logs", """body:"a \" b"""", "x:( 1, 2 )", "time:[a, b]", "y:'open quote"),
            SrqlText.tokens(" in:logs\n" + """body:"a \" b" x:( 1, 2 )  time:[a, b] y:'open quote"""),
        )
    }

    @Test
    fun decidesWhereTheAnswerIsShown() {
        assertEquals(ExploreList.LOGS, ExploreList.of("in:devices IN:Logs limit:5"))
        assertEquals(ExploreList.TRACES, ExploreList.of("in:otel_trace_summaries"))
        assertEquals(ExploreList.LOGS, ExploreList.of("in:'logs' limit:5"))
        assertNull("nothing to search", SrqlText.entity("in:"))
        assertNull(SrqlText.entity("in:\"\""))
        // What the answer has is not a row of the list.
        for (word in listOf("stats:count()", "rollup_stats:x", "bucket:5m", "downsample:5m")) {
            assertNull(word, ExploreList.of("in:logs $word"))
        }
        // The same data by another name has other columns for all that the app knows.
        assertNull(ExploreList.of("in:device"))
        assertNull(ExploreList.of("body:\"in:logs\""))
    }

    @Test
    fun readsTheLimitOfTheUser() {
        assertEquals(20, SrqlText.limit("in:logs limit:10 LIMIT:20"))
        assertEquals(20, SrqlText.limit("in:logs limit:'20'"))
        assertEquals(Int.MAX_VALUE, SrqlText.limit("in:logs limit:99999999999999999999"))
        assertNull(SrqlText.limit("in:logs limit:many body:\"limit:5\""))
    }

    @Test
    fun onlyAnAnswerThatWasCutSaysSo() {
        fun note(limit: Int, rows: Int) =
            RowList.note("in:logs limit:$limit", listOf(RowPage(result(List(rows) { """{"id":"$it"}""" }), NOW)))
        assertEquals("Showing the first 500 rows.", note(limit = 501, rows = 500))
        assertNull("the user asked for no more", note(limit = 500, rows = 500))
        assertNull("these are all", note(limit = 1_000, rows = 3))
    }
}
