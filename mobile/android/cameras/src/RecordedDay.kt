package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.long
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.WebPath
import java.time.Duration
import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject

/** A time without a gap in the recording. */
data class RecordedPart(val from: Instant, val to: Instant)

/** What the app asks for at once. All of it has the same stream [profile]. */
data class RecordingWindow(val from: Instant, val to: Instant, val profile: String?)

/** What a camera recorded on one day. */
class RecordedDay private constructor(private val blocks: List<Block>) {
    /** A piece of video as the server stores it. */
    private data class Block(val id: String, val from: Instant, val to: Instant, val profile: String?)

    /** In order, and none touches the next one. */
    val parts: List<RecordedPart> = joined(blocks)
    private val byProfile = blocks.groupBy { it.profile }.mapValues { joined(it.value) }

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
            val list = data(body)["blocks"] as? JsonArray ?: throw ApiException.Unexpected(null)
            return RecordedDay(list.mapNotNull { block(it as? JsonObject, from, to) }.sortedBy { it.from })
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
