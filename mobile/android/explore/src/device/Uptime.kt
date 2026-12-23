package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.numberText
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.state.counted
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.ui.drawing.durationText
import java.time.Duration
import java.time.Instant

/** In which state a device was in the last 7 days. The [parts] touch each other and end now. */
data class Uptime(val parts: List<Part>) {
    data class Part(val state: DeviceState, val from: Instant, val to: Instant) {
        val length: Duration = Duration.between(from, to)
    }

    private fun time(state: DeviceState): Duration =
        parts.filter { it.state == state }.fold(Duration.ZERO) { sum, part -> sum + part.length }

    /** "99.8% online in 7 days", or "98.8% online in the known 3 days" when the state was not known all of the time. */
    val title: String
        get() {
            val online = time(DeviceState.ONLINE).seconds
            val known = online + time(DeviceState.OFFLINE).seconds
            // Cut and not rounded, so that 100 means that there was no outage.
            val thousandths = if (known == 0L) WHOLE else online * WHOLE / known
            val time = if (unknown < A_MINUTE) "7 days" else "the known ${durationText(Duration.ofSeconds(known))}"
            return "${numberText(thousandths / 10.0)}% online in $time"
        }

    private val unknown: Duration
        get() = time(DeviceState.UNKNOWN)

    /** "1 outage, unknown for 4 days" */
    val detail: String?
        get() {
            val outages = parts.count { it.state == DeviceState.OFFLINE }
            return listOfNotNull(
                outages.takeIf { it > 0 }?.let { counted(it, "outage") },
                unknown.takeIf { it >= A_MINUTE }?.let { "unknown for ${durationText(it)}" },
            ).joinToString(", ").replaceFirstChar { it.uppercaseChar() }.ifEmpty { null }
        }

    /** A time of the list, such as "Offline for 17 min" and "11:43 to now". */
    data class Line(val state: DeviceState, val title: String, val detail: String)

    /** All times, the newest first. */
    fun lines(formats: Formats, now: Instant): List<Line> = parts.reversed().map { part ->
        val end = if (part.to < now) formats.moment(part.to, now) else "now"
        Line(
            part.state,
            "${part.state.word} for ${durationText(part.length)}",
            "${formats.moment(part.from, now)} to $end",
        )
    }

    companion object {
        private val LENGTH: Duration = Duration.ofDays(7)
        private val A_MINUTE: Duration = Duration.ofMinutes(1)
        private const val WHOLE = 1_000L

        /**
         * From the row of the [device] and its [changes], the newest first. [hasMore] when the server has older ones,
         * about which nothing is known here. Null when all of the time is unknown.
         */
        fun of(device: SrqlRow, changes: List<SrqlRow>, hasMore: Boolean, now: Instant): Uptime? {
            val start = now - LENGTH
            val current = device.instant("availability_changed_at")?.let { Part(DeviceState.of(device), it, now) }
            val before = (if (hasMore) changes.dropLast(1) else changes).mapNotNull(::closed)
            val parts = mutableListOf<Part>()
            var end = now
            // From now back to the start. What no part covers is unknown.
            for (part in (listOfNotNull(current) + before).sortedByDescending { it.to }) {
                val to = minOf(part.to, end)
                val from = maxOf(part.from, start)
                if (from >= to) continue
                if (to < end) parts += Part(DeviceState.UNKNOWN, to, end)
                parts += part.copy(from = from, to = to)
                end = from
            }
            if (end > start) parts += Part(DeviceState.UNKNOWN, start, end)
            return Uptime(joined(parts.reversed())).takeIf { all -> all.parts.any { it.state != DeviceState.UNKNOWN } }
        }

        /** The time that ended with the change in this [row]. */
        private fun closed(row: SrqlRow): Part? {
            val from = row.instant("from_since") ?: return null
            val to = row.instant("changed_at")?.takeIf { it > from } ?: return null
            return Part(DeviceState.of(row.text("from_state")), from, to)
        }

        private fun joined(parts: List<Part>): List<Part> = parts.fold(emptyList()) { all, part ->
            val last = all.lastOrNull()
            if (last?.state == part.state) all.dropLast(1) + last.copy(to = part.to) else all + part
        }
    }
}
