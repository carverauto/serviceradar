package com.serviceradar.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.AlertAnswer
import com.serviceradar.mobile.ui.drawing.AlertSign

/** A line of the list of alerts. At its end stand a [small] drawing, if there is one, and the age. */
@Composable
fun AlertRow(
    sign: AlertSign,
    title: String,
    detail: String,
    age: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    small: (@Composable () -> Unit)? = null,
) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val isLarge = isLargeText()
    val outer = modifier.fillMaxWidth().clickable(onClick = onClick)
        .drawBehind {
            val (front, back) = (side + if (isLarge) 0.dp else 34.dp).toPx() to side.toPx()
            val start = if (layoutDirection == LayoutDirection.Ltr) front else back
            drawRect(palette.line, Offset(start, size.height - 1), size.copy(size.width - front - back, 1f))
        }
        .heightIn(min = 68.dp).padding(horizontal = side, vertical = 10.dp)
    val words = @Composable { inner: Modifier ->
        Column(inner, Arrangement.spacedBy(2.dp)) {
            NameText(title, style = TypeScale.heading, color = palette.ink)
            if (detail.isNotEmpty()) NameText(detail, style = TypeScale.detail, color = palette.muted)
        }
    }
    if (isLarge) {
        Column(outer, Arrangement.spacedBy(Spacing.xsmall)) {
            SignMark(sign, size = 24.dp)
            words(Modifier)
            Text(age, color = palette.muted, style = TypeScale.caption)
        }
    } else {
        Row(outer, Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
            SignMark(sign, size = 24.dp)
            words(Modifier.weight(1f))
            Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(Spacing.xsmall)) {
                small?.invoke()
                Text(age, color = palette.muted, style = TypeScale.caption)
            }
        }
    }
}

/**
 * The critical alert that nobody has, at the top of the list of alerts. [drawing] takes the width up to the edge, and
 * [actions] are buttons beside each other.
 */
@Composable
fun AlertBand(
    title: String,
    detail: String,
    modifier: Modifier = Modifier,
    drawing: (@Composable () -> Unit)? = null,
    actions: @Composable ButtonRowScope.() -> Unit,
) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    WithTone(criticalTone(palette)) {
        Column(
            modifier.fillMaxWidth().background(palette.field.critical).padding(top = Spacing.medium, bottom = 18.dp),
            Arrangement.spacedBy(14.dp),
        ) {
            Row(
                Modifier.padding(horizontal = side).semantics(mergeDescendants = true) { heading() },
                Arrangement.spacedBy(12.dp),
            ) {
                SignMark(AlertSign.CRITICAL, size = 28.dp)
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    NameText(title, style = TypeScale.bandTitle)
                    if (detail.isNotEmpty()) {
                        NameText(detail, style = TypeScale.detail, color = LocalTone.current.muted)
                    }
                }
            }
            drawing?.invoke()
            ButtonRow(Modifier.padding(horizontal = side), actions)
        }
    }
}

/**
 * Several critical alerts that nobody has. Each of [items] is a title and a detail, and opens its alert. [action] is
 * one button for all of them. It is null for somebody who may not change alerts.
 */
@Composable
fun AlertBandList(items: List<Pair<String, String>>, onOpen: (index: Int) -> Unit, action: (@Composable () -> Unit)?) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    WithTone(criticalTone(palette)) {
        Column(Modifier.fillMaxWidth().background(palette.field.critical).padding(top = 6.dp, bottom = 18.dp)) {
            items.forEachIndexed { index, (title, detail) ->
                if (index > 0) HorizontalDivider(Modifier.padding(start = side), color = LocalTone.current.line)
                Row(
                    Modifier.fillMaxWidth().clickable { onOpen(index) }.padding(horizontal = side, vertical = 12.dp),
                    Arrangement.spacedBy(12.dp),
                ) {
                    SignMark(AlertSign.CRITICAL, size = 28.dp)
                    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        NameText(title, style = TypeScale.bandTitle)
                        if (detail.isNotEmpty()) {
                            NameText(detail, style = TypeScale.detail, color = LocalTone.current.muted)
                        }
                    }
                }
            }
            action?.let { Box(Modifier.padding(horizontal = side).padding(top = Spacing.small)) { it() } }
        }
    }
}

/**
 * The critical alert that nobody has, as a strip on the navigation bar of the other tabs. Pressing its words opens
 * the alert. [onAcknowledge] is null for somebody who may not change alerts.
 */
@Composable
fun AlertBar(
    title: String,
    detail: String,
    onOpen: () -> Unit,
    onAcknowledge: (() -> Unit)?,
    modifier: Modifier = Modifier,
    isBusy: Boolean = false,
) {
    val palette = LocalPalette.current
    val ground = modifier.fillMaxWidth().background(palette.field.critical).heightIn(min = 60.dp)
    WithTone(criticalTone(palette)) {
        if (isLargeText()) {
            // Beside the button only a few letters would be left.
            Column(ground) {
                BarWords(title, detail = null, Modifier.fillMaxWidth().clickable(onClick = onOpen))
                onAcknowledge?.let {
                    val side = LocalPageSide.current
                    BarButton(it, isBusy, Modifier.fillMaxWidth().padding(start = side, end = side, bottom = 10.dp))
                }
            }
        } else {
            Row(ground, verticalAlignment = Alignment.CenterVertically) {
                BarWords(title, detail, Modifier.weight(1f).clickable(onClick = onOpen))
                onAcknowledge?.let { BarButton(it, isBusy, Modifier.padding(start = 10.dp, end = 12.dp)) }
            }
        }
    }
}

@Composable
private fun BarWords(title: String, detail: String?, modifier: Modifier) = Row(
    modifier.padding(start = LocalPageSide.current, top = 10.dp, bottom = 10.dp),
    Arrangement.spacedBy(12.dp),
    Alignment.CenterVertically,
) {
    SignMark(AlertSign.CRITICAL)
    Column {
        NameText(title, style = TypeScale.label.copy(fontWeight = FontWeight.SemiBold), maxLines = 2)
        detail?.let {
            Text(
                it,
                color = LocalTone.current.muted,
                overflow = TextOverflow.Ellipsis,
                maxLines = 2,
                style = TypeScale.caption,
            )
        }
    }
}

@Composable
private fun BarButton(onAcknowledge: () -> Unit, isBusy: Boolean, modifier: Modifier) = PillButton(
    AlertAnswer.ACKNOWLEDGE.title,
    onAcknowledge,
    modifier,
    PillKind.ANSWER,
    isBusy = isBusy,
    height = 44.dp,
)
