package com.serviceradar.mobile.dashboards

import java.time.Instant

enum class Severity { OK, WARNING, CRITICAL, UNKNOWN }

/** A null [value] is a gap in the line. */
data class Point(val time: Instant, val value: Double?)

/**
 * What a panel shows. The server applied bindings, units and thresholds, so "text" is the
 * value as the user reads it.
 */
sealed interface PanelData {
    data class Value(
        val value: Double?,
        val text: String,
        val unit: String?,
        val label: String?,
        val severity: Severity?,
        val trend: List<Point>?,
    ) : PanelData

    data class Gauge(
        val value: Double?,
        val min: Double,
        val max: Double,
        val text: String,
        val unit: String?,
        val label: String?,
        val severity: Severity?,
        /** The values that the percentage comes from. */
        val trend: List<Point>? = null,
    ) : PanelData {
        /** How full the gauge is, from 0 to 1. Null when there is nothing to draw. */
        val fraction: Double?
            get() = if (value == null || max <= min) null else ((value - min) / (max - min)).coerceIn(0.0, 1.0)
    }

    data class Availability(
        /** From 0 to 1. */
        val ratio: Double?,
        val available: Long?,
        val total: Long?,
        val text: String,
        val label: String?,
        val severity: Severity?,
        /** The values that the percentage comes from. */
        val trend: List<Point>? = null,
    ) : PanelData

    data class Series(val style: Style, val unit: String?, val series: List<Line>, val truncated: Boolean) : PanelData {
        enum class Style { LINE, AREA }

        data class Line(val name: String, val points: List<Point>)
    }

    data class Categories(val unit: String?, val items: List<Item>, val truncated: Boolean) : PanelData {
        data class Item(val label: String, val value: Double?, val text: String, val severity: Severity?)
    }

    data class StatusList(val items: List<Item>, val truncated: Boolean) : PanelData {
        data class Item(val label: String, val status: Severity?, val statusText: String, val detail: String?)
    }

    /** Every row has one cell for each column. */
    data class Table(val columns: List<Column>, val rows: List<List<Cell>>, val truncated: Boolean) : PanelData {
        data class Column(val key: String, val label: String, val type: ColumnType)

        /** A type this app does not know is shown as [STRING]. */
        enum class ColumnType { STRING, NUMBER, BOOLEAN, DATETIME, OBJECT, ARRAY }
    }

    /** Every row has one cell for each column. */
    data class Pivot(val rowLabel: String, val columns: List<String>, val rows: List<Row>, val truncated: Boolean) :
        PanelData {
        data class Row(val label: String, val cells: List<Cell>)
    }

    /** A kind this app does not know. */
    data class Unsupported(val kind: String) : PanelData
}
