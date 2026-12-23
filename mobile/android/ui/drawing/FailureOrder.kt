package com.serviceradar.mobile.ui.drawing

import java.time.Instant

/** How many devices one check found offline. */
data class FailureStep(val at: Instant, val count: Int)

/**
 * A device, or several of one type, that stopped answering. [name] is "core-sw-01" or "5 access points", and for a
 * type that is drawn as a band only "Access points".
 */
class FailedGroup(val name: String, steps: List<FailureStep>) {
    val steps: List<FailureStep> = steps.filter { it.count > 0 }.sortedBy { it.at }

    internal val count = this.steps.sumOf { it.count }
}

/** A site where devices stopped answering. [at] is the check that found the first of them. */
data class FailedSite(val name: String, val devices: Int, val offline: Int, val at: Instant)

/**
 * The order in which devices failed. A line is thin while a device answers and a block since the check that missed
 * it. Devices that failed in the same check start at the same place.
 */
class FailureOrder private constructor(
    val rows: List<Row>,
    val first: Instant,
    /** Where the first check is that missed a device. */
    val firstPlace: Float,
    val isBands: Boolean,
) {
    val height: Float = rows.last().run { top + height }

    /** A block that runs from its start to now. */
    data class Bar(val start: Float, val top: Float, val height: Float)

    /** [count] stands beside a band. [isFirst] when all of it failed in the first check. */
    data class Row(
        val name: String,
        val count: Int?,
        val isFirst: Boolean,
        val top: Float,
        val height: Float,
        val bars: List<Bar>,
    )

    /** What the picture proves, in one or two sentences. */
    fun sentence(time: (Instant) -> String): String {
        fun names(rows: List<Row>) = listText(rows.map { row -> row.name + row.count?.let { " ($it)" }.orEmpty() })
        val (early, late) = rows.partition { it.isFirst }
        return when {
            late.isEmpty() -> "Offline since ${time(first)}: ${names(early)}."
            early.isEmpty() -> "Offline, the first at ${time(first)}: ${names(late)}."
            else -> "First at ${time(first)}: ${names(early)}. Then ${names(late)}."
        }
    }

    companion object {
        /** More devices than this are bands, whose height is their number. */
        const val MOST_LINES = 24

        private const val PITCH = 8.6f

        /** Null without a failure. [line] is the height of a line of text. */
        fun of(groups: List<FailedGroup>, now: Instant, line: Float = 20f): FailureOrder? {
            val failed = groups.filter { it.steps.isNotEmpty() }
            val first = failed.minOfOrNull { it.steps.first().at } ?: return null
            val window = TimeWindow.ofOutage(first, now)
            val isBands = failed.sumOf { it.count } > MOST_LINES
            val largest = failed.maxOf { it.count }
            var top = 0f
            val rows = failed.map { group ->
                val isFirst = group.steps.all { it.at == first }
                val drawn = if (isBands) maxOf(3f, 112f * group.count / largest) else PITCH * group.count
                val height = maxOf(drawn, line)
                val blockTop = top + (height - drawn) / 2
                val bars =
                    if (isBands) {
                        band(group, window, blockTop + drawn, drawn)
                    } else {
                        lines(group, window, blockTop, isFirst)
                    }
                Row(group.name, group.count.takeIf { isBands }, isFirst, top, height, bars)
                    .also { top += height + if (isBands) 10 else 9 }
            }
            return FailureOrder(rows, first, window.place(first), isBands)
        }

        /** One line for each device. Those of the first check fill their whole height. */
        private fun lines(group: FailedGroup, window: TimeWindow, top: Float, isFirst: Boolean) =
            group.steps.flatMap { step -> List(step.count) { window.place(step.at) } }.mapIndexed { index, start ->
                Bar(start, top + index * PITCH, if (isFirst) PITCH else PITCH - 2.4f)
            }

        /** Blocks on top of each other. Each one reaches down to the bottom, so that no seam is seen. */
        private fun band(group: FailedGroup, window: TimeWindow, bottom: Float, height: Float): List<Bar> {
            var failed = 0
            return group.steps.map { step ->
                failed += step.count
                val part = height * failed / group.count
                Bar(window.place(step.at), bottom - part, part)
            }
        }
    }
}

/** The same for several sites. The block of a site is as high as its devices, and its solid part as those offline. */
class SiteOrder private constructor(val rows: List<Row>) {
    val height: Float = rows.last().run { top + height }

    data class Row(
        val site: FailedSite,
        val start: Float,
        val top: Float,
        val height: Float,
        val blockTop: Float,
        val blockHeight: Float,
        val offlineHeight: Float,
    )

    fun sentence(time: (Instant) -> String): String = rows.joinToString(" ") { (site) ->
        "${site.name}: ${site.offline} of ${site.devices} devices offline since ${time(site.at)}."
    }

    companion object {
        /** Null without a site. [line] is the height of the two lines of text of a site. */
        fun of(sites: List<FailedSite>, now: Instant, line: Float = 38f): SiteOrder? {
            val failed = sites.filter { it.offline > 0 && it.devices >= it.offline }.sortedBy { it.at }
            val first = failed.firstOrNull() ?: return null
            val largest = failed.maxOf { it.devices }
            val window = TimeWindow.ofOutage(first.at, now)
            var top = 0f
            return SiteOrder(
                failed.map { site ->
                    val block = maxOf(3f, 46f * site.devices / largest)
                    val height = maxOf(line, block)
                    val offline = maxOf(3f, block * site.offline / site.devices)
                    Row(site, window.place(site.at), top, height, top + (height - block) / 2, block, offline)
                        .also { top += height + 12 }
                },
            )
        }
    }
}
