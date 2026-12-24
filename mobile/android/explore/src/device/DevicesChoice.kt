package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.explore.state.DeviceCounts
import com.serviceradar.mobile.explore.state.numberOf

/** One of the lists of the tab Devices, in the order of the control. */
enum class DevicesSegment(val title: String) {
    ONLINE("Online"),
    OFFLINE("Offline"),
    ALL("All"),
    ;

    /** "Offline 12", or the word alone when the number is not known. */
    fun withCount(count: Int?): String = if (count == null) title else "$title ${numberOf(count)}"

    /** What to say when the list has no devices. Null when there are none at all. */
    fun emptyText(site: String?): String? {
        val place = site?.let { " at $it" }.orEmpty()
        return when (this) {
            ONLINE -> "No device is online$place."
            OFFLINE -> "No device is offline$place."
            ALL -> if (site == null) null else "No devices$place."
        }
    }

    internal fun countIn(counts: DeviceCounts): Int = when (this) {
        ONLINE -> counts.online
        OFFLINE -> counts.offline
        ALL -> counts.total
    }
}

/** What the user wants to see on the tab Devices. */
data class DevicesChoice(
    /** Null for all sites. */
    val site: String? = null,
    /** Null until the devices are counted or the user chooses one. */
    val segment: DevicesSegment? = null,
) {
    /**
     * The segment that is shown. Without a choice it is the first one that is not known to be empty. [tally] is null
     * when the devices could not be counted.
     */
    fun shown(tally: DevicesTally?): DevicesSegment =
        segment ?: DevicesSegment.entries.firstOrNull { tally?.count(it, site) != 0 } ?: DevicesSegment.ALL

    /**
     * The choice when [new] counts take the place of the [old] ones. The segment that the first counts open stays as one
     * that the user chose, until it becomes empty. One that was empty when the user chose it stays, too. A site that is
     * gone is no choice, and without any device nothing is.
     */
    fun after(old: DevicesTally?, new: DevicesTally?): DevicesChoice {
        if (new == null) return DevicesChoice(segment = segment)
        if (new.counts.total == 0) return DevicesChoice()
        val place = site?.takeIf { name -> new.sites.any { it.site == name } }
        val kept = segment?.takeUnless { (old?.count(it, site) ?: 0) > 0 && new.count(it, place) == 0 }
        return DevicesChoice(place, DevicesChoice(place, kept).shown(new))
    }
}
