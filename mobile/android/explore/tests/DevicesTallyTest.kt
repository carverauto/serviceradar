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
        assertEquals(mapOf(DevicesSegment.OFFLINE to 2, DevicesSegment.ALL to 902), tally.segments(null))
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
    fun aSegmentThatHasBecomeEmptyIsLeft() {
        val offline = DevicesChoice(segment = DevicesSegment.UNKNOWN)
        val some = listOf(group("SITE01", "unavailable", 1), group("SITE01", "available", 1))
        assertEquals(DevicesSegment.OFFLINE, DevicesTally.of(some)?.segment(offline))
        assertEquals(DevicesSegment.ALL, DevicesTally.of(some.takeLast(1))?.segment(offline))
    }

    @Test
    fun anAnswerWithoutCountsIsNoTally() {
        assertNull(DevicesTally.of(listOf(row("""{"uid":"sr:1","availability":"available"}"""))))
    }
}
