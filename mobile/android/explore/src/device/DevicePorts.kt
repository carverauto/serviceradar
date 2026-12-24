package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.state.isOrAre
import com.serviceradar.mobile.explore.state.numberOf
import com.serviceradar.mobile.explore.text
import java.time.Instant

/** What the ports of a device carry: the newest rate by the `if_index` of the port, in bytes per second. */
data class PortRates(
    val received: Map<String, Double>,
    val sent: Map<String, Double>,
    /** The ports that had errors in the last hour. */
    val faulty: Set<String>,
    /** Why it is not known which ports had errors. */
    val errorsFailure: ApiException? = null,
) {
    internal fun bits(index: String?): Double? = listOfNotNull(received[index], sent[index]).maxOrNull()?.times(BITS)

    companion object {
        val NONE = PortRates(emptyMap(), emptyMap(), emptySet())
        private const val BITS = 8

        /** From rows with the newest first. */
        fun newest(rows: List<SrqlRow>): Map<String, Double> = buildMap {
            for (row in rows) row.text("series")?.let { port -> row.number("value")?.let { putIfAbsent(port, it) } }
        }

        /** Those with an error in any part of the time. */
        fun faulty(rows: List<SrqlRow>): Set<String> =
            rows.filter { (it.number("value") ?: 0.0) > 0 }.mapNotNull { it.text("series") }.toSet()
    }
}

/** The ports of a device: a drawing, those that carry most, what is wrong with them, and the list. */
data class DevicePorts(
    /** By their index. */
    val ports: List<Port>,
    /** Of a device that is offline they are those of the last reading. */
    val isOffline: Boolean,
    /** The device has more than these. */
    val hasMore: Boolean,
) {
    /** Without a [title] for a list that is not in parts. */
    data class Group(val title: String?, val ports: List<Port>)

    /** Those that a cable can go into. Empty when the device names none. */
    private val physical = ports.filter { it.isPhysical }

    // The page of the device

    /** The first ones that a cable can go into. */
    val drawn: List<Port> = physical.take(MOST_DRAWN)

    /** So few need no drawing and no page of their own. */
    val isFew: Boolean
        get() = !hasMore && ports.size <= FEW

    /** Those with a row there: the ones that carry most now, or all of a few, first those that are up. */
    val onPage: List<Port>
        get() = if (isFew) {
            listOf(PortChoice.UP, PortChoice.DOWN).flatMap(::groups).flatMap { it.ports }
        } else {
            ports.filter { (it.load ?: 0.0) > 0 }.sortedWith(BY_LOAD).take(MOST_BUSY)
        }

    /**
     * "36 of 48 ports are up", or "29 of 48 ports are up, 4 unknown". It counts what a cable can go into, and all ports
     * when the only such one is down, because the [faults] have its name already.
     */
    val title: String
        get() {
            val isInFaults = !isFew && physical.singleOrNull()?.state == PortState.DOWN
            val counted = if (physical.isEmpty() || isInFaults) ports else physical
            val unknown = counted.count { it.state == PortState.UNKNOWN }
            val one = counted.singleOrNull()?.takeIf { !hasMore }
            return when {
                unknown == counted.size -> "The state of ${one?.name ?: whole(counted)} ${be(1)} unknown"

                one != null -> when (one.state) {
                    PortState.DOWN -> "${one.name} ${be(1)} down"
                    PortState.NO_LINK -> "${one.name} ${have(1)} no link"
                    PortState.OFF -> "${one.name} ${be(1)} switched off"
                    else -> "${one.name} ${be(1)} up"
                }

                else -> {
                    val up = counted.count { it.state.isUp }
                    "${numberOf(up)} of ${whole(counted)} ${be(up)} up" +
                        if (unknown > 0) ", ${numberOf(unknown)} unknown" else ""
                }
            }
        }

    /** "2 ports are down, 2 have errors", of all ports. Null without a fault, and when the few rows say it. */
    val faults: String?
        get() {
            if (isFew) return null
            val faults = listOf(PortState.DOWN, PortState.ERRORS)
                .map { state -> state to ports.filter { it.state == state } }.filter { it.second.isNotEmpty() }
            return faults.mapIndexed { index, (state, those) ->
                val verb = if (state == PortState.DOWN) be(those.size) + " down" else have(those.size) + " errors"
                val subject = when {
                    hasMore && index == 0 -> "${numberOf(those.size)} of ${whole(ports)}"
                    !hasMore && those.size == 1 -> those.single().name
                    index > 0 -> numberOf(those.size)
                    else -> "${numberOf(those.size)} ports"
                }
                "$subject $verb"
            }.joinToString(", ").ifEmpty { null }
        }

    /** "48 ports", or "the first 200 ports" when the device has more. */
    private fun whole(counted: List<Port>) = "${if (hasMore) "the first " else ""}${numberOf(counted.size)} ports"

    /** "As of 11:42" for a device that is offline. */
    fun age(formats: Formats, now: Instant): String? = if (isOffline) {
        ports.mapNotNull { it.row.instant("timestamp") }.maxOrNull()?.let { ageText(it, formats, now) }
    } else {
        null
    }

    // The page of all ports

    /** What it opens on. A port that the app does not know can be up, and the server finds it. */
    val firstChoice: PortChoice
        get() = if (hasMore || ports.any { it.state.isUp }) PortChoice.UP else PortChoice.DOWN

    /** Where the [faults] are. */
    val choiceOfFaults: PortChoice
        get() = if (ports.any { it.state == PortState.DOWN }) PortChoice.DOWN else PortChoice.UP

    /** "Up 38", or "Up" when nobody knows how many there are. */
    fun title(choice: PortChoice): String =
        if (hasMore) choice.title else "${choice.title} ${numberOf(ports.count(choice::has))}"

    /**
     * The ports as they are on the front of the device. Those that are not up are in groups, because one that nobody
     * uses is no fault. A device with more ports than the app knows has them in the order of the server.
     */
    fun groups(choice: PortChoice): List<Group> {
        val those = ports.filter(choice::has)
        return when {
            those.isEmpty() -> emptyList()

            hasMore -> listOf(Group(null, those))

            choice != PortChoice.DOWN -> listOf(Group(null, inOrder(those)))

            else -> {
                val byState = inOrder(those).groupBy { it.state }
                PortState.entries.mapNotNull { state -> byState[state]?.let { Group(state.title, it) } }
            }
        }
    }

    /** Its ports have several states, and no title says which. */
    fun namesState(choice: PortChoice): Boolean = choice == PortChoice.ALL || (choice == PortChoice.DOWN && hasMore)

    /** What stands in place of the ports. */
    fun emptyText(choice: PortChoice): String = when (choice) {
        PortChoice.UP -> "No port ${be(1)} up."
        PortChoice.DOWN -> "No port ${be(1)} down."
        PortChoice.ALL -> "No ports are known."
    }

    /** What the server cannot find. */
    fun note(choice: PortChoice): String? =
        "Ports that never reported a state are only under All.".takeIf { hasMore && choice == PortChoice.DOWN }

    private fun be(count: Int) = when {
        isOffline -> if (count == 1) "was" else "were"
        else -> isOrAre(count)
    }

    private fun have(count: Int) = when {
        isOffline -> "had"
        count == 1 -> "has"
        else -> "have"
    }

    companion object {
        /** Of what was read [at] this time, before the device went offline. */
        internal fun ageText(at: Instant, formats: Formats, now: Instant) = "As of ${formats.moment(at, now)}"

        private const val MOST_DRAWN = 48
        private const val MOST_BUSY = 3
        private const val FEW = 3
        private val BY_LOAD: Comparator<Port> = compareByDescending<Port> { it.load }.thenBy { it.index }

        /** First those that a cable can go into, each by its name. */
        private fun inOrder(ports: List<Port>): List<Port> = ports.map { it to NaturalName(it.name) }
            .sortedWith(compareBy({ !it.first.isPhysical }, { it.second }, { it.first.index })).map { it.first }

        fun of(rows: List<SrqlRow>, rates: PortRates, isOffline: Boolean, hasMore: Boolean): DevicePorts {
            val ports = rows.map { row ->
                val index = row.text("if_index")
                val state = Port.state(row, hasErrors = !isOffline && index in rates.faulty)
                Port(row, state, rates.bits(index).takeIf { state.isUp && !isOffline })
            }
            return DevicePorts(ports.sortedBy { it.index }, isOffline, hasMore)
        }
    }
}
