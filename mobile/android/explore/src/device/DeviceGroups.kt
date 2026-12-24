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
    /** "17 min" for a device that is offline, among others that are. */
    val value: String,
    /** "since 11:43" */
    val below: String?,
    /** The row stands among devices in other states, so that its own has to be seen. */
    val namesState: Boolean,
)

/** Devices of a list below one [title], such as "Offline at Porto". It is null when the control above says it all. */
data class DeviceGroup(val title: String?, val rows: List<DeviceRow>) {
    companion object {
        /** The [rows] of a search or a filter, by their state. The server has put them in order. */
        fun byState(rows: List<ExploreRow>, formats: Formats, now: Instant): List<DeviceGroup> {
            val byState = rows.groupBy { DeviceState.of(it.source) }
            return DeviceState.entries.mapNotNull { state ->
                byState[state]?.let { devices ->
                    DeviceGroup(state.word, devices.map { row(it, hasSite = true, namesState = false, formats, now) })
                }
            }
        }

        /** The [rows] of a [segment] as one list. [isWhole] when they are all of it. Without rows there is no group. */
        fun of(
            segment: DevicesSegment,
            rows: List<ExploreRow>,
            isWhole: Boolean,
            site: String?,
            formats: Formats,
            now: Instant,
        ): List<DeviceGroup> {
            if (rows.isEmpty()) return emptyList()
            val isAll = segment == DevicesSegment.ALL
            val ordered = if (segment == DevicesSegment.OFFLINE && isWhole) firstToFailFirst(rows) else rows
            val title = site?.let { "${if (isAll) "All devices" else segment.title} at $it" }
            return listOf(
                DeviceGroup(title, ordered.map { row(it, hasSite = site == null, namesState = isAll, formats, now) }),
            )
        }

        /** The server knows no order by the change. */
        private fun firstToFailFirst(rows: List<ExploreRow>): List<ExploreRow> =
            rows.sortedWith(compareBy({ changedAt(it.source) ?: Instant.MAX }, { shortName(it.source) }))

        private fun changedAt(row: SrqlRow): Instant? = row.instant("availability_changed_at")

        private fun row(
            row: ExploreRow,
            hasSite: Boolean,
            namesState: Boolean,
            formats: Formats,
            now: Instant,
        ): DeviceRow {
            val state = DeviceState.of(row.source)
            val since = changedAt(row.source)
            val showsLength = state == DeviceState.OFFLINE && !namesState
            val length = since?.let { lengthText(it, now) }
            return DeviceRow(
                row,
                state,
                shortName(row.source),
                placeText(row.source, hasSite),
                value = length?.takeIf { showsLength } ?: state.word,
                below = if (showsLength) {
                    since?.let {
                        "since ${formats.point(it, now)}"
                    }
                } else {
                    length?.let { "for $it" }
                },
                namesState,
            )
        }
    }
}
