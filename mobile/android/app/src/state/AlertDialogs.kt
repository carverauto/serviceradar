package com.serviceradar.mobile.state

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.SnoozeTime
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.MessageDialog
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.PillKind
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** What the app asks before an action, and how one ended that no page can say. */
@Composable
fun AlertDialogs(screens: Screens, installation: String) {
    val formats = rememberFormats()
    val result by screens.alerts.result.collectAsState()
    result?.let { MessageDialog(it.title, it.message(installation, formats), screens.alerts::dismissResult) }

    val question by screens.alerts.question.collectAsState()
    question?.let {
        AlertSheet(it.title, it.message, onClose = { screens.alerts.answer(isYes = false) }) {
            PillButton(it.yes, { screens.alerts.answer(isYes = true) }, Modifier.fillMaxWidth())
            PillButton(it.no, { screens.alerts.answer(isYes = false) }, Modifier.fillMaxWidth(), PillKind.ANSWER)
        }
    }
}

/** For how long the user wants to hear nothing. [name] is what the alert is about, when that is known. */
@Composable
fun SnoozeSheet(name: String?, now: Instant, onChoose: (SnoozeTime) -> Unit, onClose: () -> Unit) {
    val formats = rememberFormats()
    val title = name?.let { stringResource(R.string.snooze_title, it) } ?: stringResource(R.string.snooze_this_alert)
    AlertSheet(title, stringResource(R.string.snooze_message), onClose) {
        // Two choices stand side by side only while there is room.
        val columns = if (LocalDensity.current.fontScale > LARGE_TEXT) 1 else 2
        for (line in SnoozeTime.entries.chunked(columns)) {
            Row(horizontalArrangement = Arrangement.spacedBy(Spacing.betweenButtons)) {
                for (time in line) {
                    val end = stringResource(R.string.until, formats.moment(now + time.length, now))
                    SnoozeChoice(time.label, end, Modifier.weight(1f)) {
                        onClose()
                        onChoose(time)
                    }
                }
            }
        }
        PillButton(stringResource(R.string.cancel), onClose, Modifier.fillMaxWidth())
    }
}

private const val LARGE_TEXT = 1.3f

@Composable
private fun SnoozeChoice(label: String, end: String, modifier: Modifier, onChoose: () -> Unit) {
    val palette = LocalPalette.current
    Surface(onChoose, modifier, shape = RoundedCornerShape(Radius.control), color = palette.selected) {
        Column(
            Modifier.heightIn(min = 72.dp).padding(horizontal = 18.dp, vertical = 12.dp),
            Arrangement.Center,
            Alignment.Start,
        ) {
            Text(label, color = palette.ink, style = TypeScale.button)
            Text(end, color = palette.muted, style = TypeScale.detail)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AlertSheet(
    title: String,
    message: String,
    onClose: () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val palette = LocalPalette.current
    ModalBottomSheet(
        onClose,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        shape = RoundedCornerShape(topStart = Radius.sheet, topEnd = Radius.sheet),
        containerColor = palette.surface,
        contentColor = palette.ink,
    ) {
        Column(
            Modifier.verticalScroll(
                rememberScrollState(),
            ).padding(horizontal = Spacing.side).padding(bottom = Spacing.large),
            Arrangement.spacedBy(Spacing.betweenButtons),
        ) {
            Text(title, Modifier.semantics { heading() }, style = TypeScale.bandTitle)
            Text(message, Modifier.padding(bottom = Spacing.small), color = palette.muted, style = TypeScale.detail)
            content()
        }
    }
}
