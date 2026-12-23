package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.long
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.ui.drawing.durationText
import java.time.Duration
import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject

/** A time without a gap in the recording. */
data class RecordedPart(val from: Instant, val to: Instant)

/** A time that is missing. While it goes on it is [isOpen] and ends now. */
data class RecordingGap(
    val from: Instant,
    val to: Instant,
    val isOpen: Boolean,
    /** Null when the server does not know it for all of the time, or has different ones. */
    val reason: String?,
) {
    /** "2 h 10 min" */
    val length: String
        get() = durationText(Duration.between(from, to))
}

/** What the app asks for at once. All of it has the same stream [profile]. */
data class RecordingWindow(val from: Instant, val to: Instant, val profile: String?)

/** What a camera recorded on one day. */
class RecordedDay private constructor(
    private val blocks: List<Block>,
    private val reported: List<Gap>,
    private val start: Instant,
    private val end: Instant,
) {
    /** A piece of video as the server stores it. */
    private data class Block(val id: String, val from: Instant, val to: Instant, val profile: String?)

    /** What the server knows about a time without video. The [end] is null while it goes on. */
    private data class Gap(val start: Instant, val end: Instant?, val reason: String?) {
        fun touches(from: Instant, to: Instant) = start < to && (end == null || end > from)
    }

    /** In order, and none touches the next one. */
    val parts: List<RecordedPart> = joined(blocks)

    private val byProfile = blocks.groupBy { it.profile }.mapValues { joined(it.value) }

    /**
     * The times between the [parts]. Before the first and after the last one there is only what the server calls a gap,
     * because the recording can have begun and ended as planned. One that goes on ends [now].
     */
    fun gaps(now: Instant): List<RecordingGap> {
        val (first, last) = (parts.firstOrNull() ?: return emptyList()) to parts.last()
        val between = parts.zipWithNext { before, after -> gap(before.to, after.from) }
        val after = reportedIn(last.to, minOf(now, end))
        val goesOn = now < end && reported.any { it.end == null }
        return reportedIn(start, first.from) + between +
            after.mapIndexed { index, gap -> gap.copy(isOpen = goesOn && index == after.lastIndex) }
    }

    /** What the server calls a gap in this time. One that follows another without a break is a part of it. */
    private fun reportedIn(from: Instant, to: Instant): List<RecordingGap> {
        if (from >= to) return emptyList()
        val times = mutableListOf<RecordedPart>()
        for (gap in reported.filter { it.touches(from, to) }.sortedBy { it.start }) {
            val (start, end) = maxOf(gap.start, from) to minOf(gap.end ?: to, to)
            val last = times.lastOrNull()
            if (last == null || start > last.to + TOLERANCE) {
                times += RecordedPart(start, end)
            } else if (end > last.to) {
                times[times.lastIndex] = last.copy(to = end)
            }
        }
        return times.map { gap(it.from, it.to) }
    }

    /** It has the reason that the server has for all of it. */
    private fun gap(from: Instant, to: Instant): RecordingGap {
        val inside = reported.filter { it.touches(from, to) }
        var known = from
        for (gap in inside.sortedBy { it.start }) {
            if (gap.start > known + TOLERANCE) break
            known = maxOf(known, gap.end ?: to)
        }
        val reason = inside.map { it.reason }.distinct().singleOrNull()
        return RecordingGap(from, to, isOpen = false, reason.takeIf { known >= to - TOLERANCE })
    }

    fun partAt(time: Instant): RecordedPart? = parts.find { time >= it.from && time < it.to }

    /** The first part that starts after [time]. */
    fun next(time: Instant): RecordedPart? = parts.find { it.from > time }

    /** The last part that was over at [time]. */
    fun previous(time: Instant): RecordedPart? = parts.findLast { it.to <= time }

    /** The block that has the picture of [time]. */
    fun blockAt(time: Instant): String? = blocks.find { time >= it.from && time < it.to }?.id

    /**
     * What to play at [time], for ten minutes at most: the [preferred] profile, or else the one that goes on
     * longest. Null in a gap.
     */
    fun window(time: Instant, preferred: String? = null): RecordingWindow? {
        val ends = byProfile
            .mapNotNull { (profile, parts) -> parts.find { time >= it.from && time < it.to }?.let { profile to it.to } }
        val (profile, end) = ends.find { it.first == preferred } ?: ends.maxByOrNull { it.second } ?: return null
        return RecordingWindow(time, minOf(end, time + MAX_WINDOW), profile)
    }

    companion object {
        private val MAX_WINDOW: Duration = Duration.ofMinutes(10)

        /** Blocks follow each other with small differences in time, which are no gaps. */
        private val TOLERANCE: Duration = Duration.ofSeconds(1)

        /**
         * Reads the blocks that can be played, without what lies outside [from] and [to].
         *
         * @throws ApiException.Unexpected when [body] is not a timeline.
         */
        fun decode(body: ByteArray, from: Instant, to: Instant): RecordedDay {
            val data = data(body)
            val list = data["blocks"] as? JsonArray ?: throw ApiException.Unexpected(null)
            val gaps = (data["gaps"] as? JsonArray).orEmpty().mapNotNull { gap(it as? JsonObject) }
            val blocks = list.mapNotNull { block(it as? JsonObject, from, to) }.sortedBy { it.from }
            return RecordedDay(blocks, gaps, from, to)
        }

        private fun gap(entry: JsonObject?): Gap? {
            val start = entry?.long("start_us")?.let(::instantOfMicros) ?: return null
            val isOpen = entry.boolean("open?") == true
            val end = entry.long("end_us")?.let(::instantOfMicros).takeIf { !isOpen }
            if (end == null && !isOpen) return null
            return Gap(start, end, entry.string("reason")?.let(RecordingText::reason))
        }

        /** Returns null for one that the app cannot show. */
        private fun block(entry: JsonObject?, dayStart: Instant, dayEnd: Instant): Block? {
            if (entry?.boolean("playable?") != true) return null
            val from = entry.long("timeline_start_us")?.let(::instantOfMicros) ?: return null
            val to = entry.long("timeline_end_us")?.let(::instantOfMicros) ?: return null
            val id = entry.string("id")?.takeIf(WebPath::isId) ?: return null
            val profile = entry.string("stream_profile_id")
            return Block(id, maxOf(from, dayStart), minOf(to, dayEnd), profile).takeIf { it.from < it.to }
        }

        private fun joined(blocks: List<Block>): List<RecordedPart> {
            val parts = mutableListOf<RecordedPart>()
            for (block in blocks) {
                val last = parts.lastOrNull()
                if (last == null || block.from > last.to + TOLERANCE) {
                    parts += RecordedPart(block.from, block.to)
                } else if (block.to > last.to) {
                    parts[parts.lastIndex] = last.copy(to = block.to)
                }
            }
            return parts
        }
    }
}
