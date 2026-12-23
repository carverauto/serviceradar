package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.double
import com.serviceradar.mobile.core.long
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.PanelData.Table.ColumnType
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

internal fun panelData(data: JsonObject): PanelData = when (val kind = data.text("kind")) {
    "value" -> value(data)
    "gauge" -> gauge(data)
    "availability" -> availability(data)
    "series" -> series(data)
    "categories" -> categories(data)
    "status_list" -> statusList(data)
    "table" -> table(data)
    "pivot" -> pivot(data)
    "map" -> MapData.decode(data)
    else -> PanelData.Unsupported(kind)
}

private fun value(data: JsonObject) = PanelData.Value(
    value = data.double("value"),
    text = data.text("text"),
    unit = data.string("unit"),
    label = data.string("label"),
    severity = data.severity("severity"),
    trend = trend(data),
)

private fun gauge(data: JsonObject) = PanelData.Gauge(
    value = data.double("value"),
    min = data.double("min") ?: malformed(),
    max = data.double("max") ?: malformed(),
    text = data.text("text"),
    unit = data.string("unit"),
    label = data.string("label"),
    severity = data.severity("severity"),
    trend = trend(data),
)

private fun availability(data: JsonObject) = PanelData.Availability(
    ratio = data.double("ratio"),
    available = data.long("available"),
    total = data.long("total"),
    text = data.text("text"),
    label = data.string("label"),
    severity = data.severity("severity"),
    trend = trend(data),
)

private fun series(data: JsonObject) = PanelData.Series(
    style = if (data.text("style") == "area") PanelData.Series.Style.AREA else PanelData.Series.Style.LINE,
    unit = data.string("unit"),
    series = data.objects("series") { line ->
        PanelData.Series.Line(line.text("name"), line.array("points").decodeEach(::point))
    },
    truncated = data.flag("truncated"),
)

private fun categories(data: JsonObject) = PanelData.Categories(
    unit = data.string("unit"),
    items = data.objects("items") { item ->
        PanelData.Categories.Item(
            label = item.text("label"),
            value = item.double("value"),
            text = item.text("text"),
            severity = item.severity("severity"),
        )
    },
    truncated = data.flag("truncated"),
)

private fun statusList(data: JsonObject) = PanelData.StatusList(
    items = data.objects("items") { item ->
        PanelData.StatusList.Item(
            label = item.text("label"),
            status = item.severity("status"),
            statusText = item.text("status_text"),
            detail = item.string("detail"),
        )
    },
    truncated = data.flag("truncated"),
)

private fun table(data: JsonObject): PanelData.Table {
    // A skipped column would shift the cells of every row, so a malformed one spoils the table.
    val columns =
        data.array("columns").map {
            val column = it as? JsonObject ?: malformed()
            val type = enumOrNull(column.text("type")) ?: ColumnType.STRING
            PanelData.Table.Column(column.text("key"), column.text("label"), type)
        }
    val rows = data.array("rows").decodeEach { cells(it, columns.size) }
    return PanelData.Table(columns, rows, data.flag("truncated"))
}

private fun pivot(data: JsonObject): PanelData.Pivot {
    val columns = data.array("columns").map(::plainText)
    val rows =
        data.objects("rows") { row ->
            PanelData.Pivot.Row(row.text("label"), cells(row["cells"], columns.size))
        }
    return PanelData.Pivot(data.text("row_label"), columns, rows, data.flag("truncated"))
}

private fun cells(row: JsonElement?, count: Int): List<Cell> {
    if (row !is JsonArray || row.size != count) malformed()
    return row.map(Cell::of)
}

private fun trend(data: JsonObject): List<Point>? = (data["trend"] as? JsonArray)?.decodeEach(::point)

private fun point(element: JsonElement): Point {
    if (element !is JsonArray || element.size != 2) malformed()
    val (time, value) = element
    if (value is JsonNull) return Point(parseTime(plainText(time)), null)
    val number = (value as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull?.takeIf { it.isFinite() }
    return Point(parseTime(plainText(time)), number ?: malformed())
}

/** Null when nothing judged the value. A severity this app does not know is [Severity.UNKNOWN]. */
private fun JsonObject.severity(name: String): Severity? = string(name)?.let { enumOrNull(it) ?: Severity.UNKNOWN }
