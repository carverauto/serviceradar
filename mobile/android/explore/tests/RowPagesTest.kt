package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.view.RowView
import io.kotest.property.Arb
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.checkAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RowPagesTest {
    private fun shown(pages: List<List<String>>) =
        RowPages.rows(pages.map { RowPage(result(it), NOW) }) { row, at -> ExploreList.EVENTS.row(row, FORMATS, at) }

    /** While the user scrolls, new rows arrive at the server and push the old ones down. */
    @Test
    fun newRowsOnTheServerNeitherHideNorRepeatARow() {
        var repeats = 0
        runBlocking {
            checkAll(2_000, Arb.int(1..7), Arb.list(Arb.int(0..5), 1..12)) { size, arrivals ->
                var newest = 30
                val pages = mutableListOf<List<Int>>()
                for (arrived in arrivals) {
                    newest += arrived
                    val stored = (newest downTo 1).toList()
                    pages += stored.drop(pages.size * size).take(size)
                }
                val keys = shown(pages.map { page -> page.map { """{"id":"$it"}""" } }).map { it.key }
                val loaded = pages.flatten()
                assertEquals("each row once, where it was seen first", loaded.distinct().map { "$it" }, keys)
                val older = (loaded.first() downTo loaded.min()).map { "$it" }
                assertEquals("no gap below the first row", emptyList<String>(), older - keys)
                if (loaded.size > keys.size) repeats++
            }
        }
        assertTrue("$repeats runs with repeats", repeats > 500)
    }

    @Test
    fun rowsWithoutAKeyAreAllShown() {
        val same = """{"message":"login"}"""
        assertEquals(4, shown(listOf(listOf(same, same), listOf(same, same))).size)
    }

    /** A list can have 10,000 rows, and the screen is built again with every page. */
    @Test
    fun onlyTheRowsThatAreSeenAreWritten() {
        var written = 0
        val page = RowPage(result(List(1_000) { """{"id":"$it"}""" }), NOW)
        val rows = RowPages.rows(listOf(page)) { row, _ ->
            ExploreRow(row.text("id"), row) { RowView(checkNotNull(row.text("id"))).also { written++ } }
        }
        assertEquals(1_000, rows.size)
        assertEquals("7", rows[7].row.title)
        assertEquals(1, written)
    }

    @Test
    fun theAgeSaysWhatMakesTheRowsNewer() {
        val page = RowPage(result(emptyList()), NOW)
        fun hint(pages: Int, refreshes: Boolean) =
            RowPages.age(List(pages) { page }, refreshes, FORMATS)?.substringAfter(". ")
        assertEquals("Refreshes every minute.", hint(pages = 1, refreshes = true))
        assertEquals("Pull down to refresh.", hint(pages = 2, refreshes = true))
        assertEquals("Pull down to refresh.", hint(pages = 1, refreshes = false))
        assertNull(hint(pages = 0, refreshes = true))
    }
}
