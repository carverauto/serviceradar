package com.serviceradar.mobile.panels

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.dashboards.view.LineChart
import com.serviceradar.mobile.dashboards.view.PanelView
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.dashboards.view.Spot
import com.serviceradar.mobile.design.Palette
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.LocalPalette

private val LINE_WIDTH = 2.dp
private val BAR_HEIGHT = 8.dp
private const val AREA_OPACITY = 0.12f

/** Lines over time with their axes, and a legend when there is more than one. */
@Composable
fun LineChartView(chart: LineChart, modifier: Modifier = Modifier) {
    val palette = LocalPalette.current
    val labels = MaterialTheme.typography.bodySmall
    Column(
        modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = chart.description },
        verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
    ) {
        chart.unit?.let { Text(it, color = palette.muted, style = labels) }
        Plot(chart)
        Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween) {
            Text(chart.start, color = palette.muted, style = labels)
            if (chart.end != chart.start) Text(chart.end, color = palette.muted, style = labels)
        }
        if (chart.lines.size > 1) Legend(chart)
    }
}

@Composable
private fun Plot(chart: LineChart) {
    val palette = LocalPalette.current
    val measurer = rememberTextMeasurer()
    val style = MaterialTheme.typography.bodySmall.copy(color = palette.muted)
    // Larger text needs more room between the lines of the grid.
    val height = 160.dp * LocalDensity.current.fontScale.coerceIn(1f, 2f)
    Canvas(Modifier.fillMaxWidth().height(height)) {
        val ticks = chart.ticks.map { it to measurer.measure(it.text, style) }
        val gutter = ticks.maxOf { it.second.size.width } + Spacing.small.toPx()
        val inset = ticks.maxOf { it.second.size.height } / 2f
        val area = Rect(gutter, inset, size.width - LINE_WIDTH.toPx(), size.height - inset)
        // A panel narrower than the numbers of its axis has no room for the lines.
        if (area.width <= 0f || area.height <= 0f) return@Canvas
        for ((tick, text) in ticks) {
            val y = area.at(Spot(0f, tick.y)).y
            drawLine(palette.line, Offset(area.left, y), Offset(size.width, y), 1.dp.toPx())
            drawText(text, topLeft = Offset(gutter - Spacing.small.toPx() - text.size.width, y - text.size.height / 2f))
        }
        drawLines(chart, area, palette)
    }
}

/** A small chart without axes, next to a value. */
@Composable
fun TrendView(chart: LineChart, modifier: Modifier = Modifier) {
    val palette = LocalPalette.current
    Canvas(modifier.fillMaxWidth().height(40.dp).clearAndSetSemantics { contentDescription = chart.description }) {
        val edge = LINE_WIDTH.toPx()
        val area = Rect(edge, edge, size.width - edge, size.height - edge)
        if (area.width > 0f && area.height > 0f) drawLines(chart, area, palette)
    }
}

private fun DrawScope.drawLines(chart: LineChart, area: Rect, palette: Palette) {
    val stroke = Stroke(LINE_WIDTH.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round)
    // The first line is the most important one, so it is drawn last.
    for (line in chart.lines.asReversed()) {
        val color = line.color(palette)
        for (part in line.parts) {
            val spots = part.map(area::at)
            if (spots.size == 1) {
                drawCircle(color, LINE_WIDTH.toPx() * 2, spots.single())
                continue
            }
            val path = Path().apply {
                moveTo(spots.first().x, spots.first().y)
                spots.drop(1).forEach { lineTo(it.x, it.y) }
            }
            drawPath(path, color, style = stroke)
            if (!chart.isArea) continue
            val base = area.at(Spot(0f, chart.zero)).y
            path.lineTo(spots.last().x, base)
            path.lineTo(spots.first().x, base)
            path.close()
            drawPath(path, color, AREA_OPACITY)
        }
    }
}

private fun Rect.at(spot: Spot) = Offset(left + spot.x * width, bottom - spot.y * height)

private fun LineChart.Line.color(palette: Palette): Color = color?.let(palette.chart::get) ?: palette.muted

@Composable
private fun Legend(chart: LineChart) = FlowRow(
    horizontalArrangement = Arrangement.spacedBy(Spacing.medium),
    verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
) {
    for (line in chart.lines) {
        Row(
            horizontalArrangement = Arrangement.spacedBy(Spacing.xsmall),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(Modifier.size(Spacing.medium, LINE_WIDTH).background(line.color(LocalPalette.current)))
            Text(line.name, style = MaterialTheme.typography.bodySmall)
            Text(line.latest, color = LocalPalette.current.muted, style = MaterialTheme.typography.bodySmall)
        }
    }
}

@Composable
fun MeterView(meter: PanelView.Meter, color: Color, modifier: Modifier = Modifier) = Track(
    start = 0f,
    end = meter.filled,
    height = BAR_HEIGHT,
    color = color,
    modifier = modifier.clearAndSetSemantics { contentDescription = meter.description },
)

/** The row next to it says the value. */
@Composable
fun BarView(bar: RowView.Bar, modifier: Modifier = Modifier) =
    Track(bar.start, bar.end, BAR_HEIGHT, LocalPalette.current.chart.first(), modifier.clearAndSetSemantics {})

@Composable
private fun Track(start: Float, end: Float, height: Dp, color: Color, modifier: Modifier) {
    val radius = RoundedCornerShape(height / 2)
    Canvas(modifier.fillMaxWidth().height(height).background(LocalPalette.current.subtle, radius)) {
        if (!(end > start)) return@Canvas
        val corner = CornerRadius(size.height / 2)
        val left = size.width * start
        drawRoundRect(color, Offset(left, 0f), Size(size.width * (end - start), size.height), corner)
    }
}
