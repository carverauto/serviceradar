package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.int
import kotlinx.serialization.json.JsonObject

/** A place on a grid of [COLUMNS] columns, counted from 0. The limits are those of the web interface. */
data class PanelLayout(val x: Int, val y: Int, val width: Int, val height: Int) {
    infix fun overlaps(other: PanelLayout): Boolean = x < other.x + other.width && other.x < x + width &&
        y < other.y + other.height && other.y < y + height

    companion object {
        const val COLUMNS = 12

        internal fun decode(layout: JsonObject): PanelLayout {
            val x = (layout.int("x") ?: 0).coerceIn(0, COLUMNS - 1)
            return PanelLayout(
                x = x,
                y = (layout.int("y") ?: 0).coerceIn(0, 1_000),
                width = (layout.int("w") ?: COLUMNS).coerceIn(1, COLUMNS - x),
                height = (layout.int("h") ?: 4).coerceIn(2, 16),
            )
        }
    }
}

/** Row by row, from left to right within a row, and in stored order at the same place. */
private fun List<Panel>.inReadingOrder() = sortedWith(compareBy({ it.layout.y }, { it.layout.x }))

/** The rows of a phone screen: one panel each, or two value panels that follow each other. */
fun List<Panel>.phoneRows(): List<List<Panel>> {
    val rows = mutableListOf<List<Panel>>()
    for (panel in inReadingOrder()) {
        val before = rows.lastOrNull()?.singleOrNull()
        if (panel.isValue && before?.isValue == true) {
            rows[rows.lastIndex] = listOf(before, panel)
        } else {
            rows += listOf(panel)
        }
    }
    return rows
}

/** The authored grid of a tablet screen. A panel that would cover an earlier one moves down. */
fun List<Panel>.tabletGrid(): List<Panel> {
    val placed = mutableListOf<Panel>()
    for (panel in inReadingOrder()) {
        var layout = panel.layout
        while (true) {
            val covered = placed.firstOrNull { it.layout overlaps layout } ?: break
            layout = layout.copy(y = covered.layout.y + covered.layout.height)
        }
        placed += panel.copy(layout = layout)
    }
    return placed
}
