package com.serviceradar.mobile.state

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.AlertResult
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.AnswerBar
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.NameText
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.drawing.AlertAnswer
import com.serviceradar.mobile.ui.drawing.AlertStage
import com.serviceradar.mobile.ui.isLowScreen
import java.time.Instant

/** The bar below an alert: how the last answer ended, and what the user can do now. */
@Composable
internal fun AlertAnswers(screen: AlertScreen, alert: Alert, place: Place, formats: Formats, now: Instant) {
    val result by screen.result.collectAsState()
    val around by screen.around.collectAsState()
    AnswersTo(alert, screen.id, around?.device?.name, place, formats, now, result)
}

/**
 * The answers to the [alert] with this [id]. [name] is its device. [onOpen] opens the alert from another page, which
 * says with [caption] what is answered when that is not plain.
 */
@Composable
internal fun AnswersTo(
    alert: Alert,
    id: String,
    name: String?,
    place: Place,
    formats: Formats,
    now: Instant,
    result: AlertResult? = null,
    caption: String? = null,
    onOpen: (() -> Unit)? = null,
) {
    val palette = LocalPalette.current
    val changing by place.screens.alerts.changing.collectAsState()
    var sent by rememberSaveable { mutableStateOf<AlertAnswer?>(null) }
    var isSnoozing by rememberSaveable { mutableStateOf(false) }
    val stage = when {
        alert.isSnoozed(now) -> AlertStage.SNOOZED
        alert.isAcknowledged -> AlertStage.ACKNOWLEDGED
        else -> AlertStage.OPEN
    }

    fun send(action: AlertAction) {
        sent = action.kind.answer
        place.screens.alerts.change(id, alert.title, action)
    }

    fun answer(answer: AlertAnswer) = when (answer) {
        AlertAnswer.ACKNOWLEDGE -> send(AlertAction.Acknowledge)
        AlertAnswer.SNOOZE -> isSnoozing = true
        AlertAnswer.END_SNOOZE -> send(AlertAction.Unsnooze)
        AlertAnswer.RESOLVE -> send(AlertAction.Resolve)
    }

    Column(Modifier.fillMaxWidth().background(palette.surface).navigationBarsPadding()) {
        result?.let {
            HorizontalDivider(color = palette.line)
            // Nothing else tells somebody who cannot see the screen.
            Text(
                it.message(place.installation, formats),
                Modifier.fillMaxWidth().background(palette.raised).semantics { liveRegion = LiveRegionMode.Polite }
                    .padding(horizontal = LocalPageSide.current, vertical = 12.dp),
                color = palette.ink,
                style = TypeScale.label,
            )
        }
        // On a phone on its side the page needs the height more.
        val isLow = isLowScreen()
        caption?.takeIf { !isLow }?.let {
            HorizontalDivider(color = palette.line)
            NameText(
                it,
                Modifier.padding(horizontal = LocalPageSide.current).padding(top = 10.dp),
                TypeScale.label,
                palette.ink,
                maxLines = 2,
            )
        }
        val page = alert.id?.let { WebPath.of("/alerts", it) }
        if (place.areas.canChangeAlerts && alert.isOpen) {
            val busy = if (id in changing) sent ?: stage.answers.first() else null
            AnswerBar(stage, ::answer, busy = busy, hasLine = caption == null || isLow, isLow = isLow) { close ->
                onOpen?.let {
                    MenuItem(stringResource(R.string.open_this_alert)) {
                        close()
                        it()
                    }
                }
                for (kind in alert.actions(now).filter { it.answer !in stage.answers }) {
                    MenuItem(kind.label, id !in changing) {
                        close()
                        answer(kind.answer)
                    }
                }
                page?.let {
                    MenuItem(stringResource(R.string.open_in_browser)) {
                        close()
                        place.openPage(it)
                    }
                }
            }
        } else if (page != null) {
            HorizontalDivider(color = palette.line)
            PillButton(
                stringResource(R.string.open_in_browser),
                { place.openPage(page) },
                Modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current, vertical = 10.dp),
            )
        }
    }
    if (isSnoozing) {
        SnoozeSheet(name, now, { send(AlertAction.Snooze(it)) }) { isSnoozing = false }
    }
}

@Composable
private fun MenuItem(text: String, isEnabled: Boolean = true, onClick: () -> Unit) =
    DropdownMenuItem(text = { Text(text) }, onClick = onClick, enabled = isEnabled)

private val AlertAction.Kind.answer: AlertAnswer
    get() = when (this) {
        AlertAction.Kind.ACKNOWLEDGE -> AlertAnswer.ACKNOWLEDGE
        AlertAction.Kind.SNOOZE -> AlertAnswer.SNOOZE
        AlertAction.Kind.UNSNOOZE -> AlertAnswer.END_SNOOZE
        AlertAction.Kind.RESOLVE -> AlertAnswer.RESOLVE
    }
