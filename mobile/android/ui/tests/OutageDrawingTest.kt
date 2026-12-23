package com.serviceradar.mobile.ui.drawing

import java.time.Duration
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class OutageDrawingTest {
    @Test
    fun `the order of failure`() {
        for (expected in cases["failures"].list) {
            val groups = expected["groups"].list.map { FailedGroup(it["name"].text, it["steps"].steps) }
            val order = FailureOrder.of(groups, expected["now"].time)!!
            assertClose(
                listOf(expected["first"], expected["height"]).map {
                    it.number
                },
                listOf(order.firstPlace, order.height),
            )
            assertEquals(expected["rows"].list.size, order.rows.size)
            for ((row, wanted) in order.rows.zip(expected["rows"].list)) {
                assertEquals(row.name, wanted["count"].optional?.int, row.count)
                assertEquals(row.name, wanted["is_first"].flag, row.isFirst)
                assertClose(wanted["top"].numbers, listOf(row.top))
                assertClose(wanted["bars"].numbers, row.bars.flatMap { listOf(it.start, it.top, it.height) })
            }
            assertEquals(expected["sentence"].text, order.sentence(::clock))
        }
    }

    @Test
    fun `the order of sites`() {
        val expected = cases["sites"]
        val sites = expected["sites"].list.map {
            FailedSite(it["name"].text, it["devices"].int, it["offline"].int, it["at"].time)
        }
        val order = SiteOrder.of(sites, expected["now"].time)!!
        assertClose(expected["height"].numbers, listOf(order.height))
        assertEquals(expected["rows"].list.size, order.rows.size)
        for ((row, wanted) in order.rows.zip(expected["rows"].list)) {
            assertClose(
                listOf("start", "top", "block", "offline").flatMap { wanted[it].numbers },
                listOf(row.start, row.top, row.blockTop, row.blockHeight, row.offlineHeight),
            )
        }
        assertEquals(expected["sentence"].text, order.sentence(::clock))
    }

    @Test
    fun `nothing is drawn without a failure`() {
        val now = cases["sites"]["now"].time
        assertNull(FailureOrder.of(listOf(FailedGroup("2 cameras", listOf(FailureStep(now, 0)))), now))
        assertNull(SiteOrder.of(listOf(FailedSite("Mill Street", 4, 0, now)), now))
    }

    @Test
    fun `the outages of a day`() {
        for (expected in cases["days"].list) {
            val sites = expected["sites"].list.map { site ->
                SiteOutages(
                    site["name"].text,
                    site["outages"].list.map { Outage(it[0].time, it[1].optional?.time, it[2].int) },
                )
            }
            val now = cases["ticks"][0]["now"].time
            val lanes = DayLanes(sites, expected["other_sites"].int, now)
            for ((row, wanted) in lanes.rows.zip(expected["rows"].list)) {
                assertClose(wanted["blocks"].numbers, row.blocks.flatMap { listOf(it.start, it.end, it.depth) })
                assertEquals(wanted["named"].optional?.let { row.blocks[it.int] }, row.named)
                assertEquals(wanted["label"].text, row.label)
            }
            assertEquals(expected["sentence"].text, lanes.sentence)
        }
    }

    @Test
    fun `the bars beside the events`() {
        val marks = mapOf(
            "critical" to EventMark.Open(Trouble.CRITICAL),
            "warning" to EventMark.Open(Trouble.WARNING),
            "over" to EventMark.Over(Duration.ofMinutes(10)),
            "action" to EventMark.Action,
        )
        for (expected in cases["events"].list) {
            val lanes = EventLanes(expected["marks"].list.map { marks.getValue(it.text) })
            assertEquals(expected["lanes"].list.map { it.optional?.int }, lanes.lanes)
            val passing = expected["passing"].list.map { row -> row.list.map { it.int } }
            assertEquals(passing, lanes.lanes.indices.map(lanes::passing))
        }
    }
}
