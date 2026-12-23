package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Cell
import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.PanelData.Table.ColumnType
import com.serviceradar.mobile.dashboards.Point
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.LineChart
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.dashboards.view.row
import com.serviceradar.mobile.dashboards.view.text
import kotlinx.serialization.json.JsonObject

/** The answer to a query whose rows the app knows nothing about. */
object ResultView {
    /** The first of [columns] is the title. A row that is one object shows the fields of that object. */
    fun row(columns: List<String>, source: SrqlRow, formats: Formats): RowView {
        val only = (source[columns.singleOrNull()] as? Cell.Nested)?.value as? JsonObject
        val fields = if (only == null) source else source.nested(columns.single())
        val names = if (only == null) columns else only.keys.sorted()
        // Which column holds times is not known, and other text stays as it is.
        return row(names.map { RowView.Field(it, text(fields[it] ?: Cell.Empty, ColumnType.DATETIME, formats)) })
    }

    /** The oldest point first. A point without a time has no place. */
    private fun points(rows: List<SrqlRow>): List<Point> =
        rows.mapNotNull { row -> row.instant("timestamp")?.let { Point(it, row.number("value")) } }.sortedBy { it.time }

    /** A line for each series when the query asked for buckets of time, or null. */
    fun chart(query: String, rows: List<SrqlRow>, formats: Formats): LineChart? {
        val points = rows.filter { "timestamp" in it && "value" in it }
        if (points.isEmpty() || !SrqlText.hasBuckets(query)) return null
        val lines = points.groupBy { it.text("series").orEmpty() }
            .map { (name, of) -> PanelData.Series.Line(name, points(of)) }.sortedBy { it.name }
        return LineChart.of(
            PanelData.Series(PanelData.Series.Style.LINE, unit = null, lines, truncated = false),
            formats,
        )
    }
}
