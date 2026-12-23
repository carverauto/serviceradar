package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.state.lengthText
import java.time.Instant

/** A device of the list. */
data class DeviceRow(
    /** What a tap opens. */
    val row: ExploreRow,
    val state: DeviceState,
    val name: String,
    /** "Switch at Porto" */
    val detail: String?,
    /** "17 min" for a device that is offline. */
    val value: String,
    /** "since 11:43" */
    val below: String?,
)

/** The devices of a list in one state, such as "Offline at Porto". */
data class DeviceGroup(val title: String, val state: DeviceState, val rows: List<DeviceRow>) {
    companion object {
        /**
         * The [rows] of a list. [isWhole] when they are all of it, and can be put in order. [tally] is null when the
         * devices could not be counted.
         */
        fun of(
            rows: List<ExploreRow>,
            isWhole: Boolean,
            tally: DevicesTally?,
            choice: DevicesChoice,
            formats: Formats,
            now: Instant,
        ): List<DeviceGroup> {
            val segment = tally?.segment(choice) ?: DevicesSegment.ALL
            val site = choice.site ?: tally?.onlySiteOffline.takeIf { segment == DevicesSegment.OFFLINE }
            val ordered = if (isWhole) ordered(rows, segment) else rows
            val byState = ordered.groupBy { DeviceState.of(it.source) }
            return DeviceState.entries.mapNotNull { state ->
                val devices = byState[state] ?: return@mapNotNull null
                DeviceGroup(
                    if (site == null) state.word else "${state.word} at $site",
                    state,
                    devices.map { row(it, state, hasSite = site == null, formats, now) },
                )
            }
        }

        /** First those that failed first, or those that were seen last. The server knows no order by the change. */
        private fun ordered(rows: List<ExploreRow>, segment: DevicesSegment): List<ExploreRow> = when (segment) {
            DevicesSegment.OFFLINE ->
                rows.sortedWith(compareBy({ changedAt(it.source) ?: Instant.MAX }, { shortName(it.source) }))

            DevicesSegment.UNKNOWN ->
                rows.sortedByDescending { it.source.instant("last_seen_time") ?: Instant.MIN }

            DevicesSegment.ALL -> rows
        }

        private fun changedAt(row: SrqlRow): Instant? = row.instant("availability_changed_at")

        private fun row(
            row: ExploreRow,
            state: DeviceState,
            hasSite: Boolean,
            formats: Formats,
            now: Instant,
        ): DeviceRow {
            val since = changedAt(row.source)
            val isOffline = state == DeviceState.OFFLINE
            val length = since?.let { lengthText(it, now) }
            return DeviceRow(
                row,
                state,
                shortName(row.source),
                placeText(row.source, hasSite),
                value = length?.takeIf { isOffline } ?: state.word,
                below = if (isOffline) since?.let { "since ${formats.point(it, now)}" } else length?.let { "for $it" },
            )
        }
    }
}
