package com.serviceradar.mobile.dashboards.view

import com.serviceradar.mobile.dashboards.Cell
import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.PanelData.Table.ColumnType
import com.serviceradar.mobile.dashboards.Severity

/** One entry of a list, a table or a bar chart. */
data class RowView(
    val title: String,
    val detail: String? = null,
    val value: String? = null,
    val status: Severity? = null,
    val bar: Bar? = null,
    /** Everything there is to say about the row. Empty when the row shows it already. */
    val fields: List<Field> = emptyList(),
) {
    data class Field(val label: String, val value: String)

    /** A bar between two places, from 0 at the left to 1 at the right. */
    data class Bar(val start: Float, val end: Float)
}

/** A longer list shows this many rows until the user asks for all. */
const val FIRST_ROWS = 10

const val NO_VALUE = "-"

/** A phone has no room for more columns next to the first. The others are in the fields. */
internal const val DETAIL_COLUMNS = 2

internal fun rows(data: PanelData.StatusList): List<RowView> =
    data.items.map { RowView(it.label, it.detail, it.statusText, it.status) }

internal fun rows(data: PanelData.Categories): List<RowView> {
    val axis = barAxis(data)
    return data.items.map { item ->
        val bar = item.value?.let { listOf(axis.position(0.0), axis.position(it)).sorted() }
        RowView(
            item.label,
            value = if (item.value == null) item.text else withUnit(item.text, data.unit),
            status = item.severity,
            bar = bar?.let { (start, end) -> RowView.Bar(start, end) },
        )
    }
}

/** What a screen reader says before the bars, or null when there is no bar. */
internal fun description(data: PanelData.Categories): String? {
    val values = data.items.mapNotNull { it.value }
    if (values.isEmpty()) return null
    val (lowest, highest) = listOf(values.min(), values.max()).map { withUnit(numberText(it), data.unit) }
    return "Bar chart. Lowest $lowest, highest $highest."
}

/** Bars start at 0, and the longest one ends at the edge. */
private fun barAxis(data: PanelData.Categories): BarAxis {
    val values = data.items.mapNotNull { it.value } + 0.0
    return BarAxis(values.min(), values.max())
}

private class BarAxis(private val low: Double, private val high: Double) {
    // Halves, because the difference of two large numbers can be too large for a Double.
    fun position(value: Double): Float =
        if (low == high) 0f else ((value / 2 - low / 2) / (high / 2 - low / 2)).coerceIn(0.0, 1.0).toFloat()
}

internal fun rows(data: PanelData.Table, formats: Formats): List<RowView> = data.rows.map { cells ->
    row(data.columns.zip(cells) { column, cell -> RowView.Field(column.label, text(cell, column.type, formats)) })
}

internal fun rows(data: PanelData.Pivot, formats: Formats): List<RowView> = data.rows.map { row ->
    val cells = data.columns.zip(row.cells) { label, cell ->
        RowView.Field(label, text(cell, ColumnType.STRING, formats))
    }
    row(listOf(RowView.Field(data.rowLabel, row.label)) + cells)
}

/** The first field is the title, and the next ones are below it. */
fun row(fields: List<RowView.Field>): RowView {
    val detail = fields.drop(1).take(DETAIL_COLUMNS).joinToString(", ") { "${it.label}: ${it.value}" }
    return RowView(
        title = fields.firstOrNull()?.value.orEmpty(),
        detail = detail.ifEmpty { null },
        fields = if (fields.size > 1 + DETAIL_COLUMNS) fields else emptyList(),
    )
}

/** [cell] in words. A text is written as a time only in a column of times. */
fun text(cell: Cell, type: ColumnType, formats: Formats): String = when (cell) {
    Cell.Empty -> NO_VALUE

    is Cell.Bool -> if (cell.value) "Yes" else "No"

    // The server writes a whole number of some types as "40.0".
    is Cell.Number -> cell.text.removeSuffix(".0")

    is Cell.Text ->
        (if (type == ColumnType.DATETIME) formats.dateTime(cell.value) else cell.value).ifEmpty { NO_VALUE }

    is Cell.Nested -> cell.value.toString()
}
