package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.MetricChart
import com.serviceradar.mobile.explore.RecordView
import com.serviceradar.mobile.explore.ResultView
import com.serviceradar.mobile.explore.TraceQueries
import com.serviceradar.mobile.explore.TraceView
import com.serviceradar.mobile.explore.row
import java.time.Instant
import java.time.ZoneOffset
import java.util.Locale

/**
 * Bytes are refused as a whole, or decode to rows whose every number can be read. Every screen can show
 * such rows, whatever they hold.
 */
object SrqlResultFuzz {
    private val formats = Formats(ZoneOffset.UTC, Locale.ROOT)
    private val now = Instant.parse("2026-06-12T12:00:00Z")

    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        val result =
            try {
                SrqlResult.decode(data)
            } catch (_: ApiException.Unexpected) {
                return
            }
        check(result.columns.distinct() == result.columns) { result.columns }
        check(result.next != "")
        for (row in result.rows) {
            row.values.filterIsInstance<Cell.Number>().forEach { check(!it.value.isNaN()) }
            views(result, row).forEach { check(it.title.isNotEmpty()) { row } }
        }
        val trace = TraceView.of(result.rows.firstOrNull(), result, formats, now)
        for (bar in trace?.spans.orEmpty().mapNotNull { it.bar }) {
            check(0 <= bar.start && bar.start <= bar.end && bar.end <= 1)
        }
        ResultView.chart("in:timeseries_metrics bucket:1m", result.rows, formats)
        MetricChart.traffic("sr:1", index = 1, TimeRange.LAST_HOUR).view(result.rows, formats)
    }

    /** The row as each of the screens shows it. */
    private fun views(result: SrqlResult, row: SrqlRow): List<RowView> {
        val lists = ExploreList.entries.flatMap {
            listOf(it.row(row, formats, now).row, RecordView.of(it, row, formats, now).summary)
        }
        InterfaceView.fields(row, formats)
        val trace = "0123456789abcdef0123456789abcdef"
        val at = RecordView.of(ExploreList.LOGS, row, formats, now).time
        TraceQueries.spans(trace, row, at)
        TraceQueries.logs(trace, row, at, now)
        return lists + listOf(
            Alert(row).details(formats, now).summary,
            DeviceView.of(row, formats).state,
            DeviceView.change(row, formats),
            DeviceView.camera(row).row,
            InterfaceView.row(row).row,
            ResultView.row(result.columns, row, formats),
        )
    }
}
