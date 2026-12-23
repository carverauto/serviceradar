package com.serviceradar.mobile.ui.drawing

import java.time.Duration
import java.time.Instant

/** One outage of a site. [to] is null while it lasts. */
data class Outage(val from: Instant, val to: Instant?, val devices: Int) {
    internal fun length(now: Instant): Duration = Duration.between(from, to ?: now)
}

/** The outages of one site, or of everything when it has no name. */
data class SiteOutages(val name: String, val outages: List<Outage>)

/**
 * The outages of 24 hours, one line for each site. The length of a block is the time, its depth the number of
 * devices. [otherSites] had none and share the last line.
 */
class DayLanes(sites: List<SiteOutages>, val otherSites: Int, now: Instant) {
    val window = TimeWindow(now - Duration.ofDays(1), now)
    val rows: List<Row> = sites.map(::row)

    val otherSitesText: String get() = if (otherSites == 1) "1 other site" else "$otherSites other sites"

    data class Block(val start: Float, val end: Float, val depth: Float)

    /** [named] is the largest block of the line, and [label] is written beside it. */
    data class Row(
        val name: String,
        val blocks: List<Block>,
        val named: Block?,
        val label: String,
        internal val sentence: String,
    )

    private fun row(site: SiteOutages): Row {
        val now = window.now
        val outages = site.outages.filter { (it.to ?: now) > window.start && it.from <= now }
        val largest = outages.maxWithOrNull(compareBy({ it.devices }, { it.length(now) }))
            ?: return Row(site.name, emptyList(), null, "", "none")
        val length = durationText(largest.length(now))
        val one = "${devicesText(largest.devices)} for $length" + if (largest.to == null) " until now" else ""
        return Row(
            site.name,
            outages.map(::block),
            block(largest),
            if (largest.devices > 1) "${devicesText(largest.devices)}, $length" else length,
            if (outages.size == 1) one else "${outages.size} outages, the largest $one",
        )
    }

    private fun block(outage: Outage) = Block(
        window.place(outage.from),
        window.place(outage.to ?: window.now),
        4 + minOf(17f, 1.4f * outage.devices),
    )

    val sentence: String
        get() {
            if (rows.all { it.blocks.isEmpty() }) return "No outage in the last 24 hours."
            val parts = rows.map { if (it.name.isEmpty()) "${it.sentence}." else "${it.name}: ${it.sentence}." }
            val others = if (otherSites > 0) listOf("None at $otherSitesText.") else emptyList()
            return (listOf("Outages in the last 24 hours.") + parts + others).joinToString(" ")
        }
}
