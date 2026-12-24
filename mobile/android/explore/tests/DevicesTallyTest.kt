package com.serviceradar.mobile.explore

import com.serviceradar.mobile.explore.device.DevicesChoice
import com.serviceradar.mobile.explore.device.DevicesSegment
import com.serviceradar.mobile.explore.device.DevicesTally
import com.serviceradar.mobile.explore.state.DeviceCounts
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DevicesTallyTest {
    private fun group(site: String, state: String, devices: Int) =
        row("""{"tags.site":"$site","availability":"$state","devices":$devices}""")

    /** The server has more groups than it gives, so that a site may have more devices than were counted. */
    @Test
    fun withoutAllGroupsNoSiteHasATotal() {
        val groups = listOf(group("SITE01", "unavailable", 2), group("SITE01", "available", 3))
        val tally = checkNotNull(DevicesTally.of(groups, all = DeviceCounts(900, 2, 0)))
        assertEquals("2 offline", tally.sites.single().text)
        fun titles(site: String?) = DevicesSegment.entries.map { it.withCount(tally.count(it, site)) }
        assertEquals(listOf("Online 900", "Offline 2", "All 902"), titles(null))
        assertEquals(listOf("Online 3", "Offline 2", "All"), titles("SITE01"))
        // Nobody knows whether devices are online there, so the tab does not begin with another segment.
        val cut = DevicesTally.of(groups.take(1), all = DeviceCounts(900, 2, 0))
        assertEquals(DevicesSegment.ONLINE, DevicesChoice(site = "SITE01").shown(cut))
        assertEquals("2 of 5 offline", DevicesTally.of(groups)?.sites?.single()?.text)
    }

    @Test
    fun theSitesWithoutAPlaceAreOnlyCalledOnlineWhenTheyAre() {
        fun more(count: Int, state: String) = DevicesTally.of((1..count).map { group("SITE$it", state, 1) })?.moreSites
        assertNull(more(12, "available"))
        assertEquals("1 more site", more(13, "available"))
        assertEquals("3 more sites, all online", more(15, "available"))
        assertEquals("3 more sites", more(15, "unknown"))
    }

    @Test
    fun aSiteWithUnknownDevicesIsNotInTrouble() {
        val groups =
            listOf(group("SITE01", "available", 2), group("SITE02", "unknown", 1), group("SITE03", "unavailable", 1))
        val sites = checkNotNull(DevicesTally.of(groups)).sites
        assertEquals(listOf("SITE03", "SITE01", "SITE02"), sites.map { it.name })
        assertEquals(listOf("SITE03"), sites.filter { it.hasTrouble }.map { it.name })
        assertEquals("1 of 1 unknown", sites.last().text)
    }

    @Test
    fun withoutAChoiceTheFirstSegmentWithDevicesIsShown() {
        fun shown(vararg states: String) = DevicesChoice().shown(DevicesTally.of(states.map { group("SITE01", it, 1) }))
        assertEquals(DevicesSegment.ONLINE, shown("available", "unavailable", "unknown"))
        assertEquals(DevicesSegment.OFFLINE, shown("unavailable", "unknown"))
        assertEquals(DevicesSegment.ALL, shown("unknown"))
        assertEquals(DevicesSegment.ALL, shown())
        assertEquals(DevicesSegment.ONLINE, DevicesChoice().shown(null))
    }

    @Test
    fun onlyASegmentThatHasBecomeEmptyIsLeft() {
        val some = DevicesTally.of(listOf(group("SITE01", "unavailable", 1), group("SITE01", "available", 1)))
        val calm = DevicesTally.of(listOf(group("SITE01", "available", 2)))
        val offline = DevicesChoice("SITE01", DevicesSegment.OFFLINE)
        assertEquals(offline, offline.after(some, some))
        assertEquals(DevicesChoice("SITE01", DevicesSegment.ONLINE), offline.after(some, calm))
        // The user chose it when it was empty, or when nobody knew.
        assertEquals(offline, offline.after(calm, calm))
        assertEquals(offline, offline.after(null, calm))
        val elsewhere = DevicesTally.of(listOf(group("SITE02", "unavailable", 1)))
        assertEquals(DevicesChoice(segment = DevicesSegment.OFFLINE), offline.after(some, elsewhere))
    }

    @Test
    fun theSegmentThatTheTabBeganWithStays() {
        fun counts(vararg states: String) = DevicesTally.of(states.map { group("SITE01", it, 1) })
        val offline = DevicesChoice().after(null, counts("unavailable", "unknown"))
        assertEquals(DevicesChoice(segment = DevicesSegment.OFFLINE), offline)
        assertEquals(offline, offline.after(counts("unavailable"), counts("unavailable", "available")))
        val all = DevicesChoice().after(null, counts("unknown"))
        assertEquals(DevicesChoice(segment = DevicesSegment.ALL), all)
        assertEquals(all, all.after(counts("unknown"), counts("unknown", "available")))
        // Nothing stays of it without any device.
        assertEquals(DevicesChoice(), offline.after(null, counts()))
    }

    @Test
    fun anAnswerWithoutCountsIsNoTally() {
        assertNull(DevicesTally.of(listOf(row("""{"uid":"sr:1","availability":"available"}"""))))
    }
}
