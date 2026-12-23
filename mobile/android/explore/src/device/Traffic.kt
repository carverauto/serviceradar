package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.SrqlText
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.ui.drawing.Sample

/** What an interface receives or sends. Large counters are better, but not every interface has them. */
enum class Traffic(val title: String, private val counters: List<String>) {
    IN("In", listOf("ifHCInOctets", "ifInOctets", "network.bytes_recv")),
    OUT("Out", listOf("ifHCOutOctets", "ifOutOctets", "network.bytes_sent")),
    ;

    /** The averages in the [rows] in bits per second, the oldest first. */
    fun samples(rows: List<SrqlRow>): List<Sample> {
        val series = rows.groupBy { it.text("series") }
        return Measure.samplesOf(counters.firstNotNullOfOrNull { series[it] }.orEmpty())
            .map { sample -> sample.copy(value = sample.value?.times(BITS)) }
    }

    companion object {
        private const val BITS = 8
        private const val COUNTERS =
            "(\"ifHCInOctets\",\"ifHCOutOctets\",\"ifInOctets\",\"ifOutOctets\"," +
                "\"network.bytes_recv\",\"network.bytes_sent\")"

        /** "603.3 Mbit/s" */
        fun text(value: Double): String = rateText(value)

        /** For both directions of one interface. */
        fun query(deviceUid: String, index: Long, time: TimeRange): PartQuery {
            val width = when (time) {
                TimeRange.LAST_HOUR -> "1m"
                TimeRange.LAST_6_HOURS -> "5m"
                TimeRange.LAST_24_HOURS -> "15m"
                TimeRange.LAST_7_DAYS -> "1h"
                TimeRange.LAST_30_DAYS -> "6h"
            }
            return PartQuery(
                "in:timeseries_metrics device_id:${SrqlText.quoted(deviceUid)} if_index:$index " +
                    "metric_name:$COUNTERS time:${time.code} bucket:$width agg:rate series:metric_name " +
                    "sort:timestamp:desc",
                limit = 1200,
            )
        }
    }
}
