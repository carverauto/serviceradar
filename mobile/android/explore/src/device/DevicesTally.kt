package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.state.DeviceCounts
import com.serviceradar.mobile.explore.state.count
import com.serviceradar.mobile.explore.state.numberOf
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.explore.unpacked

/** What the list of the tab Devices has. */
enum class DevicesSegment(val title: String) {
    OFFLINE("Offline"),
    UNKNOWN("Unknown"),
    ALL("All"),
    ;

    /** "Offline 12" */
    fun withCount(count: Int): String = "$title ${numberOf(count)}"
}

/** Null is all sites, and the segment that the tab begins with. */
data class DevicesChoice(val site: String? = null, val segment: DevicesSegment? = null)

/** The devices of a site. */
data class SiteCount(
    /** Null for the devices without a site. No query finds them. */
    val site: String?,
    val counts: DeviceCounts,
    /** The server may have more devices there than it counted. */
    private val isWhole: Boolean,
) {
    val name: String = site ?: "Without a site"

    /** "12 of 31 offline", "2 of 27 unknown" or "34". */
    val text: String = when {
        counts.offline > 0 -> "${part(counts.offline)} offline"
        counts.unknown > 0 -> "${part(counts.unknown)} unknown"
        else -> numberOf(counts.total)
    }

    val hasTrouble: Boolean
        get() = counts.offline + counts.unknown > 0

    private fun part(count: Int) = if (isWhole) "${numberOf(count)} of ${numberOf(counts.total)}" else numberOf(count)
}

/** How many devices the server counted at each site and in each state. */
class DevicesTally private constructor(
    /** Of all sites. */
    val counts: DeviceCounts,
    /** Those with trouble first. Empty when no device has a site. */
    val sites: List<SiteCount>,
) {
    /** The site of all devices that are offline. */
    internal val onlySiteOffline: String? = sites.filter { it.counts.offline > 0 }.singleOrNull()?.site

    /** The sites that have a place on the tab. */
    val firstSites: List<SiteCount> = sites.take(MOST_SITES)

    /** "128 more sites, all online" */
    val moreSites: String?
        get() {
            val others = sites.drop(MOST_SITES)
            val text = "${numberOf(others.size)} more ${if (others.size == 1) "site" else "sites"}"
            return when {
                others.isEmpty() -> null
                others.size == 1 || others.any { it.hasTrouble } -> text
                else -> "$text, all online"
            }
        }

    /** What the user can choose from, with the number of devices. Empty without a choice. */
    fun segments(site: String?): Map<DevicesSegment, Int> {
        val counts = countsOf(site)
        return mapOf(
            DevicesSegment.OFFLINE to counts.offline,
            DevicesSegment.UNKNOWN to counts.unknown,
            DevicesSegment.ALL to counts.total,
        ).filterValues { it > 0 }.takeIf { it.size > 1 }.orEmpty()
    }

    /** The one that is shown. A segment that has become empty is not. */
    fun segment(choice: DevicesChoice): DevicesSegment {
        val all = segments(choice.site)
        return choice.segment?.takeIf { it in all }
            ?: if (countsOf(choice.site).offline > 0) DevicesSegment.OFFLINE else DevicesSegment.ALL
    }

    private fun countsOf(site: String?): DeviceCounts =
        if (site == null) counts else sites.find { it.site == site }?.counts ?: DeviceCounts(0, 0, 0)

    companion object {
        private const val MOST_SITES = 12

        /** What the server calls the devices without a site. */
        private const val NO_SITE = "Unknown"

        /** The server gives no more groups at once. */
        const val MOST_GROUPS = 500

        /**
         * From the answer to [DevicesQueries.bySite]. Null when it has no counts in it. [all] are those of all devices
         * when some groups may be missing.
         */
        fun of(rows: List<SrqlRow>, all: DeviceCounts? = null): DevicesTally? {
            val groups = rows.map { it.unpacked() }.filter { it.number("devices") != null }
            if (groups.isEmpty()) return null
            val sites = groups.groupBy { it.text("tags.site")?.takeIf { site -> site != NO_SITE } }
                .map { (site, rows) -> SiteCount(site, counts(rows), isWhole = all == null) }
            val order = compareBy<SiteCount> { it.site == null }.thenByDescending { it.counts.offline }
                .thenByDescending { it.counts.unknown }.thenByDescending { it.counts.total }.thenBy { it.name }
            return DevicesTally(
                all ?: counts(groups),
                if (sites.any { it.site != null }) sites.sortedWith(order) else emptyList(),
            )
        }

        private fun counts(rows: List<SrqlRow>): DeviceCounts {
            val byState = rows.groupBy { DeviceState.of(it.text("availability")) }
                .mapValues { (_, all) -> all.sumOf { it.count("devices") } }
            fun of(state: DeviceState) = byState[state] ?: 0
            return DeviceCounts(of(DeviceState.ONLINE), of(DeviceState.OFFLINE), of(DeviceState.UNKNOWN))
        }
    }
}
