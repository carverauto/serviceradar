package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.AlertSign

/**
 * The sentence at the top of Home: how many, what and where. Below it since when, and who has it. [isSmall] is for
 * one device, or only warnings. A ring turns while the app reads a newer state, and [isWorking].
 */
@Composable
fun Verdict(
    title: String,
    detail: String,
    modifier: Modifier = Modifier,
    isSmall: Boolean = false,
    isWorking: Boolean = false,
) {
    Column(
        modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current).semantics(mergeDescendants = true) {
            heading()
        },
        Arrangement.spacedBy(12.dp),
    ) {
        NameText(title, style = if (isSmall) TypeScale.smallFault else TypeScale.verdict)
        Row(horizontalArrangement = Arrangement.spacedBy(Spacing.small)) {
            if (isWorking) {
                val ring = Modifier.padding(top = 2.dp).size(18.dp).clearAndSetSemantics {}
                CircularProgressIndicator(ring, LocalTone.current.link, strokeWidth = 2.dp)
            }
            if (detail.isNotEmpty()) NameText(detail, style = TypeScale.body, color = LocalTone.current.muted)
        }
    }
}

/** The top of the page of an alert. */
@Composable
fun AlertHeadline(title: String, detail: String, sign: AlertSign, modifier: Modifier = Modifier) {
    val outer = modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current)
        .semantics(mergeDescendants = true) { heading() }
    val words = @Composable {
        Column(verticalArrangement = Arrangement.spacedBy(Spacing.small)) {
            NameText(title, style = TypeScale.alertTitle)
            if (detail.isNotEmpty()) NameText(detail, style = TypeScale.body, color = LocalTone.current.muted)
        }
    }
    if (isLargeText()) {
        Column(outer, Arrangement.spacedBy(Spacing.small)) {
            SignMark(sign, size = 28.dp)
            words()
        }
    } else {
        Row(outer, Arrangement.spacedBy(14.dp)) {
            SignMark(sign, Modifier.padding(top = 3.dp), 28.dp)
            words()
        }
    }
}

/** The sign of an alert. Each one has its own form, and grows with the text. */
@Composable
fun SignMark(sign: AlertSign, modifier: Modifier = Modifier, size: Dp = 22.dp) {
    val tone = LocalTone.current
    val (icon, color) = when (sign) {
        AlertSign.CRITICAL -> R.drawable.ic_sign_critical to tone.critical
        AlertSign.WARNING -> R.drawable.ic_sign_warning to tone.warning
        AlertSign.INFO -> R.drawable.ic_sign_info to tone.muted
        AlertSign.SNOOZED -> R.drawable.ic_snooze to tone.muted
        AlertSign.RESOLVED -> R.drawable.ic_sign_resolved to tone.muted
    }
    Icon(painterResource(icon), sign.word, modifier.size(size * LocalDensity.current.fontScale), color)
}

/** The title of a part of a page, with something to press at its end. */
@Composable
fun SectionHeader(title: String, modifier: Modifier = Modifier, trailing: @Composable () -> Unit = {}) {
    Row(
        modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current)
            .padding(top = Spacing.aboveSection, bottom = Spacing.small),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            title,
            Modifier.weight(1f).semantics { heading() },
            color = LocalPalette.current.ink,
            style = TypeScale.section,
        )
        trailing()
    }
}
