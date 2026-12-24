package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlApi
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.SrqlText
import com.serviceradar.mobile.explore.state.DeviceCounts
import com.serviceradar.mobile.explore.state.StateQueries

/** What the tab Devices asks for. `contracts/mobile/page_queries.json` has the same texts. */
object DevicesQueries {
    /** The states with the fewest devices come first, so that only sites without trouble can be missing. */
    val bySite = PartQuery(
        "in:devices stats:\"count() as devices by tags.site,availability\" " +
            "sort:availability:desc,devices:desc limit:${DevicesTally.MOST_GROUPS}",
        DevicesTally.MOST_GROUPS,
    )

    /** Null when the answer has no counts in it. */
    suspend fun count(srql: SrqlApi): DevicesTally? {
        val rows = srql.query(bySite.text, limit = bySite.limit).rows
        if (rows.size < DevicesTally.MOST_GROUPS) return DevicesTally.of(rows)
        val all = StateQueries.devices.let { srql.query(it.text, limit = it.limit) }
        return DevicesTally.of(rows, DeviceCounts.of(all.rows))
    }

    /**
     * By name. The server puts the devices without a hostname last, so they need an order of their own. No two devices
     * have the same place, so that no page repeats or misses one.
     */
    private const val BY_NAME = "sort:hostname:asc,ip:asc,uid:asc"

    /** One segment of all devices, or of those at a [site]. */
    fun list(segment: DevicesSegment, site: String?): String {
        val (filter, sort) = when (segment) {
            DevicesSegment.ONLINE -> "availability:available" to BY_NAME
            DevicesSegment.OFFLINE -> "availability:unavailable" to "sort:last_seen:desc"
            DevicesSegment.ALL -> null to BY_NAME
        }
        val place = site?.let { "tags.site:(${SrqlText.quoted(it)})" }
        return listOfNotNull("in:devices", filter, place, sort).joinToString(" ")
    }
}
