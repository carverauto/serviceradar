package com.serviceradar.mobile.dashboards

import io.kotest.property.Arb
import io.kotest.property.arbitrary.bind
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.of
import io.kotest.property.checkAll
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PanelLayoutTest {
    private data class Placed(val type: String, val x: Int, val y: Int, val w: Int, val h: Int)

    private val placed =
        Arb.bind(
            Arb.of("stat", "count", "gauge", "table", "added_later"),
            Arb.int(-2..14),
            Arb.int(-1..6),
            Arb.int(-1..14),
            Arb.int(-1..20),
            ::Placed,
        )

    private val order = compareBy<Panel>({ it.layout.y }, { it.layout.x }, { it.id.toInt() })

    /** Panels as the server sends them. Their ids are their places in stored order. */
    private fun panels(placed: List<Placed>): List<Panel> {
        val panels =
            placed.withIndex().joinToString { (index, panel) ->
                val layout = """{"x":${panel.x},"y":${panel.y},"w":${panel.w},"h":${panel.h}}"""
                """{"id":"$index","title":"","type":"${panel.type}","layout":$layout,"refresh_seconds":0}"""
            }
        val dashboard =
            """{"id":"d-1","title":"","favorite":false,"template":false,"web_path":"/dashboard/d-1","folder":null,
                "variables":[],"panels":[$panels]}"""
        return Dashboard.decode(dashboard.toByteArray()).panels
    }

    @Test
    fun aPhoneShowsOneColumnWithValuesInPairs() {
        val panels =
            panels(
                listOf(
                    Placed("table", 0, 4, 12, 6),
                    Placed("stat", 8, 0, 4, 4),
                    Placed("count", 4, 0, 4, 4),
                    Placed("stat", 0, 0, 4, 4),
                    Placed("gauge", 0, 10, 6, 4),
                    Placed("stat", 6, 10, 6, 4),
                    Placed("line", 0, 14, 12, 4),
                    Placed("stat", 0, 18, 6, 4),
                ),
            )
        val rows = panels.phoneRows().map { row -> row.joinToString(" ") { it.id } }
        assertEquals(listOf("3 2", "1", "0", "4", "5", "6", "7"), rows)
    }

    @Test
    fun aPhoneShowsEveryPanelOnceInOrder() {
        runBlocking {
            checkAll(Arb.list(placed, 0..20)) { placed ->
                val panels = panels(placed)
                val rows = panels.phoneRows()
                assertEquals(panels.sortedWith(order), rows.flatten())
                assertTrue(rows.all { it.size == 1 || (it.size == 2 && it.all { panel -> panel.isValue }) })
                val splitPairs = rows.zipWithNext().filter { (row, next) ->
                    row.size == 1 && row.single().isValue && next.first().isValue
                }
                assertEquals(emptyList<Any>(), splitPairs)
            }
        }
    }

    @Test
    fun aTabletShowsEveryPanelOnceAndNoneCoversAnother() {
        runBlocking {
            checkAll(Arb.list(placed, 0..20)) { placed ->
                val panels = panels(placed)
                val grid = panels.tabletGrid()
                assertEquals(panels.sortedWith(order).map { it.id }, grid.map { it.id })
                grid.forEachIndexed { index, panel ->
                    val authored = panels[panel.id.toInt()].layout
                    val earlier = grid.take(index).map { it.layout }
                    assertTrue(earlier.none { it overlaps panel.layout })
                    // A panel only moves down, and only when it must.
                    assertEquals(authored.copy(y = panel.layout.y), panel.layout)
                    if (earlier.none { it overlaps authored }) assertEquals(authored, panel.layout)
                }
            }
        }
    }

    @Test
    fun aPlaceStaysInsideTheGrid() {
        val (outside, wide, inside) =
            panels(listOf(Placed("stat", -1, -1, 0, 1), Placed("stat", 8, 2_000, 9, 40), Placed("stat", 6, 3, 6, 5)))
        assertEquals(PanelLayout(0, 0, 1, 2), outside.layout)
        assertEquals(PanelLayout(8, 1_000, 4, 16), wide.layout)
        assertEquals(PanelLayout(6, 3, 6, 5), inside.layout)
    }
}
