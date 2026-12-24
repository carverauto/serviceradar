package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.CameraState
import com.serviceradar.mobile.explore.CameraTally
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RecordView
import com.serviceradar.mobile.explore.ResultView
import com.serviceradar.mobile.explore.TraceQueries
import com.serviceradar.mobile.explore.TraceView
import com.serviceradar.mobile.explore.device.DeviceGroup
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DevicesChoice
import com.serviceradar.mobile.explore.device.DevicesSegment
import com.serviceradar.mobile.explore.device.DevicesTally
import com.serviceradar.mobile.explore.device.Measure
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.device.PortRates
import com.serviceradar.mobile.explore.device.Rows
import com.serviceradar.mobile.explore.device.Traffic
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
        page(result)
        for (sample in Traffic.entries.flatMap { it.samples(result.rows) }) sample.value?.let(Traffic::text)
    }

    /** The row as each of the screens shows it. */
    private fun views(result: SrqlResult, row: SrqlRow): List<RowView> {
        val lists = ExploreList.entries.flatMap {
            listOf(it.row(row, formats, now).row, RecordView.of(it, row, formats, now).summary)
        }
        InterfaceView.fields(row, formats)
        InterfaceView.age(row, ofOfflineDevice = true, formats, now)
        check(InterfaceView.stateText(row).isNotEmpty())
        DeviceView.of(row, formats, now)
        TraceQueries.spans("0123456789abcdef0123456789abcdef", row)
        return lists + listOf(
            Alert(row).details(formats, now).summary,
            DeviceView.camera(row).row,
            ResultView.row(result.columns, row, formats),
        )
    }

    /** The rows as the parts of the page of a device, and as the tab Devices. */
    private fun page(result: SrqlResult) {
        val rows = PartState.Shown(Rows(result.rows, hasMore = result.next != null))
        for (device in result.rows.take(1)) {
            val page = DevicePage(
                identity = PartState.Shown(device),
                changes = rows,
                alerts = rows,
                lastReplies = rows,
                lastLogs = rows,
                interfaces = rows,
                rates = PartState.Shown(
                    PortRates.newest(result.rows).let {
                        PortRates(it, it, PortRates.faulty(result.rows))
                    },
                ),
                cameras = rows,
                lastDay = Measure.Source.entries.associateWith { rows },
                measured = rows,
            )
            page.sections(now)
            page.uptime(now)?.let { check(it.parts.last().to == now) { it.parts } }
            page.ports()?.let { ports ->
                check(ports.title.isNotEmpty() && ports.faults != "")
                check(ports.groups(PortChoice.ALL).sumOf { it.ports.size } == ports.ports.size)
            }
            page.measureView(formats, now)
            page.logs(formats, now)
            page.alertToAnswer()
            check(!page.view(formats, now)?.sentence.isNullOrEmpty())
        }
        val tally = DevicesTally.of(result.rows)
        check(DevicesSegment.entries.all { (tally?.count(it, null) ?: 0) >= 0 })
        val devices = result.rows.map { ExploreList.DEVICES.row(it, formats, now) }
        val list = DeviceGroup.of(DevicesChoice().shown(tally), devices, isWhole = true, site = null, formats, now)
        for (groups in listOf(list, DeviceGroup.byState(devices, formats, now))) {
            check(groups.sumOf { it.rows.size } == devices.size)
        }
        CameraTally.listed(result.rows, hasMore = false).sentence
        result.rows.forEach { CameraState.text(it, now) }
    }
}
