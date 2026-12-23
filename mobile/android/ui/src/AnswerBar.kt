package com.serviceradar.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.AlertAnswer
import com.serviceradar.mobile.ui.drawing.AlertStage
import com.serviceradar.mobile.ui.drawing.undoText

/**
 * The buttons at the bottom of the page of an alert. [busy] is the answer that is on its way to the server. [menu] has
 * everything that has no button; it gets a function that closes it. A line above keeps it apart when it [hasLine]. It
 * takes less when the screen [isLow].
 */
@Composable
fun AnswerBar(
    stage: AlertStage,
    onAnswer: (AlertAnswer) -> Unit,
    modifier: Modifier = Modifier,
    busy: AlertAnswer? = null,
    isEnabled: Boolean = true,
    hasLine: Boolean = true,
    isLow: Boolean = false,
    menu: @Composable ColumnScope.(close: () -> Unit) -> Unit,
) {
    val palette = LocalPalette.current
    val space = Arrangement.spacedBy(Spacing.betweenButtons)
    val answer = @Composable { answer: AlertAnswer, inner: Modifier ->
        AnswerButton(stage, answer, busy, isEnabled, { onAnswer(answer) }, inner)
    }
    WithTone(canvasTone(palette)) {
        Column(modifier.fillMaxWidth().background(palette.surface)) {
            if (hasLine) HorizontalDivider(color = palette.line)
            val inner = Modifier.padding(horizontal = LocalPageSide.current, vertical = if (isLow) 4.dp else 10.dp)
            if (isLargeText()) {
                // Three rows of large text would hide the page, so the last answer shares its row with the menu.
                Column(inner, space) {
                    stage.answers.dropLast(1).forEach { answer(it, Modifier.fillMaxWidth()) }
                    Row(horizontalArrangement = space, verticalAlignment = Alignment.CenterVertically) {
                        answer(stage.answers.last(), Modifier.weight(1f))
                        More(menu)
                    }
                }
            } else {
                Row(inner, space, Alignment.CenterVertically) {
                    for (each in stage.answers) {
                        answer(each, if (isRound(stage, each)) Modifier else Modifier.weight(1f))
                    }
                    More(menu)
                }
            }
        }
    }
}

/** Beside Acknowledge there is only room for the symbol. */
private fun isRound(stage: AlertStage, answer: AlertAnswer) = stage == AlertStage.OPEN && answer == AlertAnswer.SNOOZE

@Composable
private fun AnswerButton(
    stage: AlertStage,
    answer: AlertAnswer,
    busy: AlertAnswer?,
    isEnabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier,
) {
    if (isRound(stage, answer) && !isLargeText()) {
        RoundButton(R.drawable.ic_snooze, answer.title, onClick, modifier, 56.dp, isEnabled && busy == null)
        return
    }
    val icon = when (answer) {
        AlertAnswer.ACKNOWLEDGE, AlertAnswer.END_SNOOZE -> null
        AlertAnswer.SNOOZE -> R.drawable.ic_snooze
        AlertAnswer.RESOLVE -> R.drawable.ic_check
    }
    val kind = if (answer == AlertAnswer.ACKNOWLEDGE) PillKind.ANSWER else PillKind.SECOND
    val isFree = busy == null || busy == answer
    PillButton(answer.title, onClick, modifier, kind, icon, isEnabled && isFree, isBusy = busy == answer)
}

@Composable
private fun More(menu: @Composable ColumnScope.(close: () -> Unit) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        RoundButton(R.drawable.ic_more, "More", { isOpen = true }, size = 56.dp)
        DropdownMenu(isOpen, { isOpen = false }) { menu { isOpen = false } }
    }
}

/** Several alerts are on their way to the server, and can still be held back. */
@Composable
fun UndoStrip(alerts: Int, seconds: Int, onUndo: () -> Unit, modifier: Modifier = Modifier) {
    val palette = LocalPalette.current
    Row(
        modifier.fillMaxWidth().background(palette.ink, RoundedCornerShape(26.dp)).heightIn(min = 52.dp)
            .padding(start = 22.dp, end = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(undoText(alerts, seconds), Modifier.weight(1f), color = palette.canvas, style = TypeScale.detail)
        TextButton(onUndo) {
            Text("Undo", color = palette.canvas, fontWeight = FontWeight.Bold, style = TypeScale.label)
        }
    }
}
