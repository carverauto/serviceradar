package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.explore.device.MeasureLine
import com.serviceradar.mobile.explore.device.PortRates
import com.serviceradar.mobile.explore.device.PortsSegment
import com.serviceradar.mobile.explore.device.Rows
import com.serviceradar.mobile.explore.device.Uptime
import com.serviceradar.mobile.ui.drawing.Sample
import java.time.Duration
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** What the shared scenarios of the page of a device do not reach. */
class DevicePartsTest {
    private val device = row("""{"availability_state":"available","availability_changed_at":"2026-06-12T11:59:00Z"}""")
    private val outage =
        row("""{"from_state":"unavailable","from_since":"2026-06-12T11:58:58Z","changed_at":"2026-06-12T11:59:00Z"}""")
    private val before = onlineUntil("11:58:58")

    private fun onlineUntil(time: String) =
        row("""{"from_state":"available","from_since":"2026-06-01T00:00:00Z","changed_at":"2026-06-12T${time}Z"}""")

    @Test
    fun aShortOutageIsNotRoundedAway() {
        assertEquals("99.9% online in 7 days", Uptime.of(device, listOf(outage, before), false, NOW)?.title)
        assertEquals("100% online in 7 days", Uptime.of(device, listOf(onlineUntil("11:59:00")), false, NOW)?.title)
    }

    @Test
    fun beforeTheLastChangeOfAPageNothingIsKnown() {
        val uptime = checkNotNull(Uptime.of(device, listOf(outage, before), hasMore = true, NOW))
        assertEquals(
            listOf(DeviceState.UNKNOWN, DeviceState.OFFLINE, DeviceState.ONLINE),
            uptime.parts.map { it.state },
        )
    }

    private fun port(index: Int, status: Int = 1, more: String = "") =
        row("""{"if_index":$index,"if_name":"p$index","if_admin_status":1,"if_oper_status":$status$more}""")

    private fun ports(vararg ports: SrqlRow, hasMore: Boolean = false) =
        DevicePorts.of(ports.toList(), PortRates.NONE.copy(faulty = setOf("2")), false, hasMore)

    @Test
    fun theTitleOfThePortsNamesASingleOne() {
        val down = port(1, 2, ""","if_alias":"Uplink"""")
        assertEquals("p1 is down", ports(down, port(3)).title)
        assertEquals("p1 is down, p2 has errors", ports(down, port(2), port(3)).title)
        assertEquals("p3 is up", ports(port(3)).title)
    }

    @Test
    fun withMorePortsThanTheAnswerTheListSaysNothingAboutTheOthers() {
        val some = ports(port(1), port(2), port(3, 2), hasMore = true)
        assertEquals("p2 has errors", some.title)
        assertEquals(listOf<String?>(null), some.groups.map { it.title })
    }

    @Test
    fun aSegmentHasOnlyItsPorts() {
        val some = ports(port(1), port(2), port(3, 2), port(4, 2, ""","if_alias":"Uplink""""))
        assertEquals(mapOf(PortsSegment.FAULTS to 2, PortsSegment.IN_USE to 2, PortsSegment.ALL to 4), some.segments)
        val names = { segment: PortsSegment -> some.groups(segment).flatMap { it.ports }.map { it.name } }
        assertEquals(listOf("p4", "p2"), names(PortsSegment.FAULTS))
        assertEquals(listOf("p2", "p1"), names(PortsSegment.IN_USE))
        // One that would show all of them again is no choice, and nobody knows the numbers of a list that goes on.
        assertEquals(emptyMap<PortsSegment, Int>(), ports(port(3, 2)).segments)
        assertEquals(emptyMap<PortsSegment, Int>(), ports(port(1), port(2), hasMore = true).segments)
    }

    @Test
    fun aLineEndsWhereMeasurementsAreMissing() {
        fun sample(minutes: Long) = Sample(NOW - Duration.ofMinutes(minutes), 1.0)
        val line = MeasureLine(TimeRange.LAST_HOUR, listOf(40L, 39, 38, 20, 19).map(::sample), NOW)
        assertEquals(
            listOf(40L to 1.0, 39L to 1.0, 38L to 1.0, 37L to null, 20L to 1.0, 19L to 1.0),
            line.samples.map { Duration.between(it.at, NOW).toMinutes() to it.value },
        )
        assertNull(line.at(NOW - Duration.ofMinutes(30)))
        assertEquals(sample(20), line.at(NOW - Duration.ofMinutes(20)))
    }

    /** Only what may work the next time has a place on the page. */
    @Test
    fun whatTheUserMayNotSeeHasNoPlace() {
        fun sections(error: ApiException) = DevicePage(
            identity = PartState.Shown(device),
            cameras = PartState.Failed(error),
            alerts = PartState.Shown(Rows(emptyList())),
        ).sections(NOW).filterKeys { it.isAsked }
        assertEquals(emptyMap<DeviceSection, Boolean>(), sections(ApiException.Forbidden()))
        assertEquals(emptyMap<DeviceSection, Boolean>(), sections(ApiException.Rejected("starrocks_required")))
        assertEquals(mapOf(DeviceSection.CAMERAS to true), sections(ApiException.ServerUnavailable(null)))
    }
}
