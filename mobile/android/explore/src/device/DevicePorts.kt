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

/** Which ports of a device the list shows. */
enum class PortsSegment(val title: String, private val states: Set<PortState>) {
    FAULTS("Faults", setOf(PortState.DOWN, PortState.ERRORS)),
    IN_USE("In use", setOf(PortState.UP, PortState.ERRORS)),
    ALL("All", PortState.entries.toSet()),
    ;

    internal fun has(port: Port): Boolean = port.state in states
}

/** The ports of a device: what is wrong with them, a drawing, and the list. */
data class DevicePorts(
    /** By their index. */
    val ports: List<Port>,
    /** Of a device that is offline they are those of the last reading. */
    val isOffline: Boolean,
    /** The device has more than these. */
    val hasMore: Boolean,
) {
    data class Group(val title: String?, val ports: List<Port>)

    /** Those that a cable can go into. Empty when the device names none. */
    private val physical = ports.filter { it.isPhysical }

    /** The first ones of them. */
    val drawn: List<Port> = physical.take(MOST_DRAWN)

    /** The first ones with a fault: those that are down stand before those with errors. */
    val faults: List<Port> = physical.ifEmpty {
        ports
    }.filter { it.state.isFault }.sortedBy { it.state }.take(MOST_FAULTS)

    /**
     * "2 ports are down, 2 have errors" or "29 of 48 ports are up, 4 unknown". It counts also the ports that are not
     * drawn. Of a device that is offline all of it is past.
     */
    val title: String
        get() {
            val counted = physical.ifEmpty { ports }
            val faults = listOf(PortState.DOWN, PortState.ERRORS)
                .map { state -> state to counted.filter { it.state == state } }.filter { it.second.isNotEmpty() }
            if (faults.isEmpty()) return howMany(counted)
            return faults.mapIndexed { index, (state, those) ->
                val verb = if (state == PortState.DOWN) be(those.size) + " down" else have(those.size) + " errors"
                val subject = when {
                    those.size == 1 && (index == 0 || !hasMore) -> those.single().name
                    index > 0 -> numberOf(those.size)
                    hasMore -> "${numberOf(those.size)} of ${whole(counted)}"
                    else -> "${numberOf(those.size)} ports"
                }
                "$subject $verb"
            }.joinToString(", ")
        }

    private fun howMany(counted: List<Port>): String {
        val unknown = counted.count { it.state == PortState.UNKNOWN }
        val one = counted.singleOrNull()?.takeIf { !hasMore }
        return when {
            unknown == counted.size -> "The state of ${one?.name ?: whole(counted)} ${be(1)} unknown"

            one != null -> when (one.state) {
                PortState.NO_LINK -> "${one.name} ${have(1)} no link"
                PortState.OFF -> "${one.name} ${be(1)} switched off"
                else -> "${one.name} ${be(1)} up"
            }

            else -> {
                val up = counted.count { it.state == PortState.UP }
                "${numberOf(up)} of ${whole(counted)} ${be(up)} up" +
                    if (unknown > 0) ", ${numberOf(unknown)} unknown" else ""
            }
        }
    }

    /** "48 ports", or "the first 200 ports" when the device has more. */
    private fun whole(counted: List<Port>) = "${if (hasMore) "the first " else ""}${numberOf(counted.size)} ports"

    /** Those that carry most now. Empty when all of them can be seen at once. */
    val busiest: List<Port>
        get() = if (isFew) emptyList() else ports.filter { (it.load ?: 0.0) > 0 }.sortedWith(BY_LOAD).take(MOST_BUSY)

    /** So few need no drawing. */
    val isFew: Boolean
        get() = !hasMore && ports.size <= FEW

    /** Those with a fault first, then by their load. Without titles in the order of the server when there are more. */
    val groups: List<Group>
        get() {
            if (hasMore) return listOf(Group(null, ports))
            val byState = ports.groupBy { it.state }
            return PortState.entries.mapNotNull { state ->
                byState[state]?.let { Group(state.title, if (state.hasLoad) it.sortedWith(BY_LOAD) else it) }
            }
        }

    /** "As of 11:42" for a device that is offline. */
    fun age(formats: Formats, now: Instant): String? = if (isOffline) {
        ports.mapNotNull { it.row.instant("timestamp") }.maxOrNull()?.let { ageText(it, formats, now) }
    } else {
        null
    }

    /** How many ports each segment has. Empty when there is nothing to choose from. */
    val segments: Map<PortsSegment, Int>
        get() = if (hasMore) {
            emptyMap()
        } else {
            PortsSegment.entries.associateWith { ports.count(it::has) }.filterValues { it > 0 }
                .takeIf { it.size > 1 }.orEmpty()
        }

    /** The [groups] of one [segment]. */
    fun groups(segment: PortsSegment): List<Group> = groups.mapNotNull { group ->
        group.copy(ports = group.ports.filter(segment::has)).takeIf { it.ports.isNotEmpty() }
    }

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
        private const val MOST_FAULTS = 4
        private const val MOST_BUSY = 3
        private const val FEW = 3

        /** Those without a speed stand last, by what they carry. */
        private val BY_LOAD: Comparator<Port> =
            compareByDescending<Port> { it.load ?: -1.0 }.thenByDescending { it.rate ?: -1.0 }.thenBy { it.index }

        fun of(rows: List<SrqlRow>, rates: PortRates, isOffline: Boolean, hasMore: Boolean): DevicePorts {
            val ports = rows.map { row ->
                val index = row.text("if_index")
                val state = Port.state(row, hasErrors = !isOffline && index in rates.faulty)
                Port(row, state, rates.bits(index).takeIf { state.hasLoad && !isOffline })
            }
            return DevicePorts(ports.sortedBy { it.index }, isOffline, hasMore)
        }
    }
}
