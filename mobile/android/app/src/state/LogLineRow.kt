package com.serviceradar.mobile.state

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.state.LogLine
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette

/** A line of the logs of a device. A tap opens all of it. */
@Composable
internal fun LogLineRow(line: LogLine, onOpen: () -> Unit) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val status = when (line.severity) {
        Severity.CRITICAL -> palette.status(Status.CRITICAL)
        Severity.WARNING -> palette.status(Status.WARNING)
        else -> null
    }
    Column(
        Modifier.fillMaxWidth().clickable(onClick = onOpen).semantics(mergeDescendants = true) {}
            .padding(horizontal = side, vertical = 7.dp).startBar(status?.fill ?: palette.outline)
            .padding(start = Spacing.medium),
        Arrangement.spacedBy(3.dp),
    ) {
        FlowRow(horizontalArrangement = Arrangement.spacedBy(Spacing.small)) {
            line.at?.let {
                Text(it, color = palette.ink, fontFamily = FontFamily.Monospace, style = TypeScale.caption)
            }
            if (status != null) {
                Text(
                    line.word,
                    color = status.foreground,
                    fontWeight = FontWeight.SemiBold,
                    style = TypeScale.caption,
                )
            }
            line.source?.let {
                Text(
                    it,
                    color = palette.muted,
                    overflow = TextOverflow.MiddleEllipsis,
                    maxLines = 1,
                    style = TypeScale.caption,
                )
            }
        }
        Text(line.text, color = palette.ink, overflow = TextOverflow.Ellipsis, maxLines = 4, style = TypeScale.detail)
    }
}

/** A coloured bar at the front of a line. */
private fun Modifier.startBar(color: Color) = drawBehind {
    val width = 4.dp.toPx()
    val start = if (layoutDirection == LayoutDirection.Ltr) 0f else size.width - width
    drawRoundRect(color, Offset(start, 0f), Size(width, size.height), CornerRadius(Radius.bar.toPx()))
}
