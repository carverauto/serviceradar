package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.state.count
import com.serviceradar.mobile.explore.state.isOrAre
import com.serviceradar.mobile.explore.state.lengthText
import com.serviceradar.mobile.explore.state.numberOf
import java.time.Duration
import java.time.Instant

// The iOS app says the same.

/** How many cameras are online. */
class CameraTally private constructor(
    private val byMark: Map<Mark, Int>,
    /** The server has more cameras than these. */
    private val hasMore: Boolean,
) {
    private val total = byMark.values.sum()
    val online: Int = byMark[Mark.ONLINE] ?: 0
    val notOnline: Int = total - online

    /** "6 of 24 cameras are not online". Null without a camera. */
    val sentence: String?
        get() {
            val state = when {
                notOnline == 0 -> "online"
                byMark.keys.all { it == Mark.ONLINE || it == Mark.OFFLINE } -> "offline"
                else -> "not online"
            }
            return when {
                total == 0 -> null

                total == 1 && !hasMore -> "The camera is $state"

                notOnline == 0 -> "${if (hasMore) "The first" else "All"} ${numberOf(total)} cameras are online"

                else -> {
                    val all = if (hasMore) "the first ${numberOf(total)}" else numberOf(total)
                    "${numberOf(notOnline)} of $all cameras ${isOrAre(notOnline)} $state"
                }
            }
        }

    companion object {
        /** From the cameras that the server counted in each state. Null when the answer has no counts in it. */
        fun of(rows: List<SrqlRow>): CameraTally? {
            val counted = rows.map { it.unpacked() }.filter { it.number("cameras") != null }
            if (counted.isEmpty()) return null
            return CameraTally(marks(counted).mapValues { (_, all) -> all.sumOf { it.count("cameras") } }, false)
        }

        /** Of the cameras of a list, which [hasMore] than these. */
        fun listed(cameras: List<SrqlRow>, hasMore: Boolean) =
            CameraTally(marks(cameras.map { it.unpacked() }).mapValues { it.value.size }, hasMore)

        private fun marks(cameras: List<SrqlRow>) = cameras.groupBy { cameraMark(it.text("availability_status")) }
    }
}

/** What stands below the name of a camera. */
object CameraState {
    /** A camera that was just active is not called so. */
    private val JUST: Duration = Duration.ofMinutes(2)

    /** "Offline, last active 3 h 10 min ago". The server does not say since when it is offline. */
    fun text(camera: SrqlRow, now: Instant): String =
        word(camera) + lastActive(camera, now)?.let { ", ${it.replaceFirstChar(Char::lowercaseChar)}" }.orEmpty()

    /** "Offline" */
    fun word(camera: SrqlRow): String = markOf(camera).word

    /** "Last active 3 h 10 min ago". Null for a camera that is online, and for one without this time. */
    fun lastActive(camera: SrqlRow, now: Instant): String? =
        camera.unpacked().instant("last_activity_at")?.takeIf { markOf(camera) != Mark.ONLINE && it <= now - JUST }
            ?.let { "Last active ${lengthText(it, now)} ago" }

    private fun markOf(camera: SrqlRow) = cameraMark(camera.unpacked().text("availability_status"))

    /** Offline, unknown, those with another word and online. In each state the order stays. */
    fun faultsFirst(cameras: List<SrqlRow>): List<SrqlRow> =
        cameras.sortedBy { rank(cameraMark(it.unpacked().text("availability_status"))) }

    /** The most severe state of the [cameras]. Null without a camera. */
    fun worst(cameras: List<SrqlRow>): Severity? = cameras.map { markOf(it) }.minByOrNull(::rank)?.severity

    private fun rank(mark: Mark): Int = when {
        mark == Mark.OFFLINE -> 0
        mark == Mark.UNKNOWN -> 1
        mark.severity != Severity.OK -> 2
        else -> 3
    }
}
