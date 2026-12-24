package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.NaturalName
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.device.PortRates
import com.serviceradar.mobile.explore.device.PortState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the shared scenarios of the ports of a device do not have. */
class DevicePortsTest {
    private fun port(index: Int, more: String = ""): SrqlRow = row(
        """{"interface_uid":"ifindex:$index","if_index":$index,"if_name":"eth$index","interface_kind":"physical",
            "if_admin_status":1,"if_oper_status":1,"speed_bps":1000}""",
    ) + row("{$more}")

    /** With the bytes per second of each port. */
    private fun ports(
        rows: List<SrqlRow>,
        loads: Map<Int, Double> = emptyMap(),
        errors: Set<Int> = emptySet(),
        isOffline: Boolean = false,
        hasMore: Boolean = false,
    ): DevicePorts {
        val rates = PortRates(loads.mapKeys { "${it.key}" }, emptyMap(), errors.map { "$it" }.toSet())
        return DevicePorts.of(rows, rates, isOffline, hasMore)
    }

    /** The faults are one row, and only the ports that work have rows of their own. */
    @Test
    fun thePortsThatWorkStandBeforeTheFaults() {
        val rows = listOf(
            port(1, DOWN),
            port(2, DOWN),
            port(3),
            port(4),
            port(5),
            port(6, OFF),
            port(7),
            port(8, UNKNOWN),
        )
        val ports = ports(rows, mapOf(3 to 5.0, 4 to 50.0, 5 to 10.0, 7 to 100.0), errors = setOf(5))
        assertEquals("4 of 8 ports are up, 1 unknown", ports.title)
        assertEquals("2 ports are down, eth5 has errors", ports.faults)
        assertEquals(listOf("eth7", "eth4", "eth5"), ports.onPage.map { it.name })
        assertEquals(PortChoice.UP to PortChoice.DOWN, ports.firstChoice to ports.choiceOfFaults)
        val faulty = ports(listOf(port(1, OFF), port(3), port(4), port(5)), errors = setOf(3, 4))
        assertEquals("2 ports have errors" to PortChoice.UP, faulty.faults to faulty.choiceOfFaults)
        assertTrue(faulty.onPage.isEmpty())
        val past = ports(rows, isOffline = true)
        assertEquals("4 of 8 ports were up, 1 unknown" to "2 ports were down", past.title to past.faults)
        assertNull(ports((1..4).map { port(it) }).faults)
    }

    @Test
    fun aFewPortsAreRowsWithTheOnesThatAreUpFirst() {
        val few = ports(listOf(port(1, DOWN), port(10), port(2)), mapOf(10 to 50.0))
        assertEquals(listOf("eth2", "eth10", "eth1"), few.onPage.map { it.name })
        assertTrue(few.isFew && few.faults == null)
        assertFalse(ports((1..4).map { port(it) }).isFew)
    }

    @Test
    fun oneRealPortHasItsName() {
        val words = mapOf(
            "" to ("eth1 is up" to null),
            FREE to ("eth1 has no link" to null),
            // Once is enough for the same words.
            DOWN to ("4 of 5 ports are up" to "eth1 is down"),
            OFF to ("eth1 is switched off" to null),
            UNKNOWN to ("The state of eth1 is unknown" to null),
        )
        val virtual = (2..5).map { port(it, """"interface_kind":"virtual"""") }
        assertEquals(words, words.mapValues { ports(listOf(port(1, it.key)) + virtual).let { it.title to it.faults } })
    }

    @Test
    fun namesStandInTheOrderOfTheirNumbers() {
        val names = listOf(
            "1", "02", "10", "eth0", "eth0.5", "eth0.40", "eth0/1", "Gi1/0/1", "gi1/0/2", "Gi1/0/10", "Gi2/0/1",
            "vlan10",
        )
        assertEquals(names, names.reversed().sortedBy(::NaturalName))
        // More digits than a number of the phone has.
        assertTrue(NaturalName("p99999999999999999999") < NaturalName("p100000000000000000000"))
        assertEquals(0, NaturalName("eth01").compareTo(NaturalName("eth1")))
    }

    /** Every port is under exactly one of Up and Down, and what nobody uses has its own title. */
    @Test
    fun eachChoiceHasItsPortsInTheOrderOfTheFront() {
        val rows = listOf(
            port(1, OFF),
            port(2, FREE),
            port(3, UNKNOWN),
            port(4, DOWN),
            port(12),
            port(11, """"if_name":"vlan1","interface_kind":"virtual""""),
            port(5),
            port(20, FREE),
        )
        val ports = ports(rows, mapOf(12 to 100.0, 5 to 1.0), errors = setOf(5))
        val names = { choice: PortChoice ->
            ports.groups(choice).map { group -> "${group.title ?: "-"}: ${group.ports.joinToString(" ") { it.name }}" }
        }
        assertEquals(listOf("-: eth5 eth12 vlan1"), names(PortChoice.UP))
        assertEquals(
            listOf("Down: eth4", "No link: eth2 eth20", "Switched off: eth1", "Unknown: eth3"),
            names(PortChoice.DOWN),
        )
        assertEquals(listOf("-: eth1 eth2 eth3 eth4 eth5 eth12 eth20 vlan1"), names(PortChoice.ALL))
        assertEquals(listOf("Up 3", "Down 5", "All 8"), PortChoice.entries.map { ports.title(it) })
        assertEquals(listOf(false, false, true), PortChoice.entries.map(ports::namesState))
        val row = ports.groups(PortChoice.ALL).single().ports[4]
        assertEquals("Up, errors in the last hour" to null, row.detail(namesState = true) to row.detail(false))
    }

    @Test
    fun aDeviceWithoutAPortThatIsUpOpensOnDown() {
        val ports = ports((1..4).map { port(it, FREE) })
        assertEquals(PortChoice.DOWN, ports.firstChoice)
        assertTrue(ports.groups(PortChoice.UP).isEmpty())
        assertEquals("No port is up." to "Up 0", ports.emptyText(PortChoice.UP) to ports.title(PortChoice.UP))
        val past = ports((1..4).map { port(it) }, isOffline = true)
        assertEquals("No port was down.", past.emptyText(PortChoice.DOWN))
    }

    /** The first ones say nothing about the others. */
    @Test
    fun aDeviceWithMorePortsThanTheAppKnowsHasNoCounts() {
        val rows = (1..200).map { port(it, if (it < 3) DOWN else "") }
        val ports = ports(rows, errors = setOf(9), hasMore = true)
        assertEquals("198 of the first 200 ports are up", ports.title)
        assertEquals("2 of the first 200 ports are down, 1 has errors", ports.faults)
        assertEquals(48, ports.drawn.size)
        assertEquals(listOf("Up", "Down", "All"), PortChoice.entries.map { ports.title(it) })
        // The cards at the front can be without a cable.
        assertEquals(PortChoice.UP, ports((1..200).map { port(it, FREE) }, hasMore = true).firstChoice)
        val page =
            ports(listOf(port(6, FREE), port(7, UNKNOWN), port(300)), mapOf(300 to 50.0), setOf(300), hasMore = true)
        val up = page.groups(PortChoice.UP).single()
        assertEquals(listOf("40%" to PortState.ERRORS), up.ports.map { it.value to it.state })
        val others = page.groups(PortChoice.DOWN).single()
        assertEquals(null to listOf("eth6", "eth7"), others.title to others.ports.map { it.name })
        assertTrue(page.namesState(PortChoice.DOWN))
        assertTrue(page.note(PortChoice.DOWN) != null && page.note(PortChoice.ALL) == null)
    }

    private companion object {
        const val DOWN = """"if_oper_status":2,"favorited":true"""
        const val FREE = """"if_oper_status":2"""
        const val OFF = """"if_admin_status":2,"if_oper_status":2"""
        const val UNKNOWN = """"if_oper_status":null"""
    }
}
