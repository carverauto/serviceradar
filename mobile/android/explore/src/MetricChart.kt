package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.Point
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.LineChart

/** A question for points over time, and the lines that its answer makes. */
data class MetricChart(
    val query: String,
    val limit: Int,
    private val unit: String?,
    private val lines: (List<SrqlRow>) -> List<PanelData.Series.Line>,
) {
    /** Null when there is nothing to draw. */
    fun view(rows: List<SrqlRow>, formats: Formats): LineChart? =
        LineChart.of(PanelData.Series(PanelData.Series.Style.LINE, unit, lines(rows), truncated = false), formats)

    /** The charts of the agent on a device. */
    enum class Agent(val title: String, private val type: String, private val metric: String) {
        CPU("CPU", "sysmon.cpu", "cpu.usage_percent"),
        MEMORY("Memory", "sysmon.memory", "memory.used_percent"),

        /** The server gives the average of all disks. */
        DISK("Disk (average)", "sysmon.disk", "disk.used_percent"),
        ;

        fun chart(deviceUid: String, time: TimeRange) = MetricChart(
            "in:timeseries_metrics device_id:${SrqlText.quoted(deviceUid)} metric_type:\"$type\" " +
                "metric_name:\"$metric\" ${buckets(time)} agg:avg sort:timestamp:desc",
            limit = 400,
            unit = "%",
        ) { rows -> listOf(PanelData.Series.Line("", points(rows))) }
    }

    companion object {
        private val RECEIVED = listOf("ifHCInOctets", "ifInOctets", "network.bytes_recv")
        private val SENT = listOf("ifHCOutOctets", "ifOutOctets", "network.bytes_sent")
        private const val COUNTERS =
            "(\"ifHCInOctets\",\"ifHCOutOctets\",\"ifInOctets\",\"ifOutOctets\"," +
                "\"network.bytes_recv\",\"network.bytes_sent\")"

        /** What one interface received and sent. */
        fun traffic(deviceUid: String, index: Long, time: TimeRange) = MetricChart(
            "in:timeseries_metrics device_id:${SrqlText.quoted(deviceUid)} if_index:$index " +
                "metric_name:$COUNTERS ${buckets(time)} agg:rate series:metric_name sort:timestamp:desc",
            limit = 1200,
            unit = "Mbit/s",
        ) { rows ->
            val bySeries = rows.groupBy { it.text("series") }
            listOf("In" to RECEIVED, "Out" to SENT).map { (name, counters) ->
                // Large counters are the better ones, but not every interface has them.
                val found = counters.firstNotNullOfOrNull { bySeries[it] }.orEmpty()
                PanelData.Series.Line(name, points(found) { bytes -> bytes * 8 / 1e6 })
            }
        }

        private fun buckets(time: TimeRange): String {
            val width = when (time) {
                TimeRange.LAST_HOUR -> "1m"
                TimeRange.LAST_6_HOURS -> "5m"
                TimeRange.LAST_24_HOURS -> "15m"
                TimeRange.LAST_7_DAYS -> "1h"
                TimeRange.LAST_30_DAYS -> "6h"
            }
            return "time:${time.code} bucket:$width"
        }

        /** The oldest point first. A point without a time has no place. */
        internal fun points(rows: List<SrqlRow>, scale: (Double) -> Double = { it }): List<Point> =
            rows.mapNotNull { row -> row.instant("timestamp")?.let { Point(it, row.number("value")?.let(scale)) } }
                .sortedBy { it.time }
    }
}
