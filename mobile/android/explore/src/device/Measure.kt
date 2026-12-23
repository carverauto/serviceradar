package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.numberText
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.ui.drawing.Sample
import java.time.Duration
import java.time.Instant
import kotlin.math.roundToLong

/** What the page of a device can draw over time. */
enum class Measure(val title: String, val source: Source, private val series: String?) {
    REPLY_TIME("Reply time", Source.REPLIES, null),
    CPU("CPU", Source.AGENT, "cpu.usage_percent"),
    MEMORY("Memory", Source.AGENT, "memory.used_percent"),

    /** The server gives the average of all disks. */
    DISK("Disk (average)", Source.AGENT, "disk.used_percent"),
    ;

    /** One question to the server. */
    enum class Source { REPLIES, AGENT }

    /** Whether an alert about the metric with this [name] is about this measure. */
    internal fun isOf(name: String): Boolean = if (series == null) name in REPLIES else name == series

    /** The measurements in the [rows] of its source, the oldest first and in the unit of [text]. */
    fun samples(rows: List<SrqlRow>): List<Sample> =
        if (series == null) replies(rows) else samplesOf(rows.filter { it.text("series") == series })

    /** "2.3 ms" or "51.5%" */
    fun text(value: Double): String = short(value) + if (this == REPLY_TIME) " ms" else "%"

    private fun short(value: Double) = numberText((value * 10).roundToLong() / 10.0)

    companion object {
        private const val NANOS_IN_MILLI = 1e6
        private const val CHECKED = "icmp_response_time_ns"
        private val REPLIES = setOf(CHECKED, "sweep.host.icmp_response_time_ns")

        /** In milliseconds. The checks of the agent count more than those of a sweep. */
        internal fun replies(rows: List<SrqlRow>): List<Sample> {
            val series = rows.groupBy { it.text("series") }
            return samplesOf(series[CHECKED] ?: series.values.firstOrNull().orEmpty())
                .map { sample -> sample.copy(value = sample.value?.div(NANOS_IN_MILLI)) }
        }

        internal fun samplesOf(rows: List<SrqlRow>): List<Sample> = rows.mapNotNull { row ->
            row.instant("timestamp")?.let { Sample(it, row.number("value")) }
        }.sortedBy { it.at }
    }
}

/** "24 hours" */
val TimeRange.title: String
    get() = when (this) {
        TimeRange.LAST_HOUR -> "1 hour"
        TimeRange.LAST_6_HOURS -> "6 hours"
        TimeRange.LAST_24_HOURS -> "24 hours"
        TimeRange.LAST_7_DAYS -> "7 days"
        TimeRange.LAST_30_DAYS -> "30 days"
    }

internal val TimeRange.length: Duration
    get() = when (this) {
        TimeRange.LAST_HOUR -> Duration.ofHours(1)
        TimeRange.LAST_6_HOURS -> Duration.ofHours(6)
        TimeRange.LAST_24_HOURS -> Duration.ofDays(1)
        TimeRange.LAST_7_DAYS -> Duration.ofDays(7)
        TimeRange.LAST_30_DAYS -> Duration.ofDays(30)
    }

/** The width of one average on the page of a device. */
internal val TimeRange.bucket: Duration
    get() = when (this) {
        TimeRange.LAST_HOUR -> Duration.ofMinutes(1)
        TimeRange.LAST_6_HOURS -> Duration.ofMinutes(5)
        TimeRange.LAST_24_HOURS -> Duration.ofMinutes(15)
        TimeRange.LAST_7_DAYS -> Duration.ofHours(2)
        TimeRange.LAST_30_DAYS -> Duration.ofHours(6)
    }

/** What the user looks at. A null [at] is the last measurement. */
data class MeasureChoice(
    val measure: Measure? = null,
    val range: TimeRange = TimeRange.LAST_24_HOURS,
    val at: Instant? = null,
)

/** Something measured over a [range] that ends now. */
class MeasureLine(range: TimeRange, known: List<Sample>, now: Instant) {
    val start: Instant = now - range.length
    val end: Instant = now
    private val known = known.filter { it.value != null && it.at >= start - range.bucket && it.at <= now }

    /** How far the measurements are apart. Some checks run less often than once in a bucket. */
    private val step: Duration = maxOf(
        range.bucket,
        this.known.zipWithNext { a, b -> Duration.between(a.at, b.at) }.sorted().let { it.getOrNull(it.size / 2) }
            ?: Duration.ZERO,
    )

    /** With a sample without a value where measurements are missing, so that no line is drawn there. */
    val samples: List<Sample> = this.known.zipWithNext { a, b ->
        val isGap = Duration.between(a.at, b.at) > step.multipliedBy(5).dividedBy(2)
        if (isGap) listOf(a, Sample(a.at + step, null)) else listOf(a)
    }.flatten() + this.known.takeLast(1)

    /** The measurement at the chosen moment. Null when there was none. */
    fun at(moment: Instant?): Sample? {
        if (moment == null) return known.lastOrNull()
        return known.minByOrNull { Duration.between(it.at, moment).abs() }
            ?.takeIf { Duration.between(it.at, moment).abs() <= step.dividedBy(2) }
    }
}
