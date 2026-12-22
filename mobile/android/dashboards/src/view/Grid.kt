package com.serviceradar.mobile.dashboards.view

import com.serviceradar.mobile.dashboards.Panel
import com.serviceradar.mobile.dashboards.PanelLayout
import com.serviceradar.mobile.dashboards.phoneRows

/** The width of a tablet held upright. */
private const val GRID_MIN_WIDTH_DP = 720

/** From this size on, text needs the whole width of a phone. */
private const val LARGE_TEXT = 1.5f

/** Whether the screen has room for the authored grid. [textScale] is 1 for the usual size. */
fun showsGrid(widthDp: Float, textScale: Float): Boolean = widthDp >= GRID_MIN_WIDTH_DP && textScale < LARGE_TEXT

/** The rows of a screen without the grid. Two values do not fit side by side with large text. */
fun List<Panel>.rows(textScale: Float): List<List<Panel>> =
    if (textScale < LARGE_TEXT) phoneRows() else phoneRows().flatten().map(::listOf)

/**
 * Where the horizontal lines of the grid are, from the top. A panel reaches from line y to line
 * y + height. Lines are at least [rowHeight] apart, and further when a panel needs more than its
 * rows give it: [needed] is the height of each panel's content.
 */
fun gridLines(layouts: List<PanelLayout>, needed: List<Int>, rowHeight: Int): List<Int> {
    val lines = mutableListOf(0)
    for (line in 1..(layouts.maxOfOrNull { it.y + it.height } ?: 0)) {
        val ending = layouts.indices.filter { layouts[it].y + layouts[it].height == line }
        val bottom = ending.maxOfOrNull { lines[layouts[it].y] + needed[it] } ?: 0
        lines += maxOf(lines.last() + rowHeight, bottom)
    }
    return lines
}
