package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.dashboards.view.gridLines
import com.serviceradar.mobile.dashboards.view.rows
import com.serviceradar.mobile.dashboards.view.showsGrid
import io.kotest.property.Arb
import io.kotest.property.arbitrary.bind
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.checkAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GridTest {
    private val panels =
        Arb.list(
            Arb.bind(Arb.int(0..11), Arb.int(0..12), Arb.int(1..12), Arb.int(2..6)) { x, y, width, height ->
                Panel("p", "", "table", PanelLayout(x, y, minOf(width, 12 - x), height), null)
            },
            0..10,
        )

    @Test
    fun everyPanelGetsTheHeightItNeedsAndCoversNoOther() {
        runBlocking {
            checkAll(1_000, panels, Arb.list(Arb.int(0..1_500), 10..10)) { stored, needed ->
                val layouts = stored.tabletGrid().map { it.layout }
                val lines = gridLines(layouts, needed, rowHeight = 50)
                // Panels that do not overlap on the grid cannot overlap between rising lines.
                assertTrue(lines.zipWithNext().all { (above, below) -> below - above >= 50 })
                for ((layout, height) in layouts.zip(needed)) {
                    assertTrue(lines[layout.y + layout.height] - lines[layout.y] >= height)
                }
            }
        }
    }

    /** At twice the usual size, a value in a quarter of a tablet is cut into single letters. */
    @Test
    fun largeTextGetsTheWholeWidth() {
        val panels = listOf("1", "2").map { Panel(it, "", "stat", PanelLayout(0, 0, 6, 2), null) }
        assertEquals(listOf(panels), panels.rows(textScale = 1.3f))
        assertEquals(panels.map(::listOf), panels.rows(textScale = 2f))
        assertTrue(showsGrid(widthDp = 800f, textScale = 1.3f))
        assertFalse(showsGrid(widthDp = 1280f, textScale = 2f))
        assertFalse(showsGrid(widthDp = 412f, textScale = 1f))
    }

    @Test
    fun aGridWithRoomKeepsItsRows() {
        val layouts = listOf(PanelLayout(0, 0, 6, 2), PanelLayout(6, 0, 6, 4), PanelLayout(0, 2, 6, 2))
        assertEquals(listOf(0, 50, 100, 150, 200), gridLines(layouts, listOf(80, 200, 10), rowHeight = 50))
        assertEquals(listOf(0, 50, 130, 180, 230), gridLines(layouts, listOf(130, 200, 10), rowHeight = 50))
    }
}
