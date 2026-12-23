package com.serviceradar.mobile.state

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.state.FailureLine
import com.serviceradar.mobile.explore.state.HomeButton
import com.serviceradar.mobile.explore.state.HomeField
import com.serviceradar.mobile.explore.state.HomeField.Situation
import com.serviceradar.mobile.explore.state.HomeOutage
import com.serviceradar.mobile.explore.state.InstallationState
import com.serviceradar.mobile.explore.state.openAlerts
import com.serviceradar.mobile.explore.state.stateText
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.ButtonRow
import com.serviceradar.mobile.ui.ButtonRowScope
import com.serviceradar.mobile.ui.CountBar
import com.serviceradar.mobile.ui.CountBars
import com.serviceradar.mobile.ui.FailureOrderDrawing
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.LocalTone
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.PillKind
import com.serviceradar.mobile.ui.SiteOrderDrawing
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.Verdict
import com.serviceradar.mobile.ui.drawing.FailureOrder
import com.serviceradar.mobile.ui.isLargeText
import java.time.Instant

/** What is broken, the drawing that proves it, and what the user can do about it. */
@Composable
internal fun HomeFieldPart(
    field: HomeField,
    state: InstallationState,
    formats: Formats,
    place: Place,
    frame: Frame,
    onOpen: (Alert) -> Unit,
) = StateField(field.situation.ground) {
    HomeTop(place.installation, field.situation.isOnField, frame)
    if (field.situation == Situation.LOADING) return@StateField Skeleton()
    val isOld = field.situation == Situation.OLD
    Verdict(
        field.title.orEmpty(),
        field.detail.orEmpty(),
        Modifier.padding(top = 14.dp),
        isSmall = field.situation == Situation.FAULT || field.situation == Situation.UNKNOWN,
        isWorking = isOld && state.isAsking,
    )
    // What the user can do does not wait below a long text.
    val isLarge = isLargeText()
    if (isLarge) Buttons(field, state, place, frame, onOpen)
    val outage = remember(state, frame.now) { HomeOutage.of(state, frame.now) }
    if (outage != null) {
        OutagePart(outage, state, isOld, formats, frame.now)
    } else if (field.situation == Situation.FAULT) {
        // Only alerts are open, and no device is offline.
        for (alert in remember(state, frame.now) { state.openAlerts(frame.now).take(MOST_ALERTS) }) {
            AlertLine(alert, alert.stateText(state.access.email, formats, frame.now), frame.now, onOpen = onOpen)
        }
    }
    if (!isLarge) Buttons(field, state, place, frame, onOpen)
}

@Composable
private fun Buttons(field: HomeField, state: InstallationState, place: Place, frame: Frame, onOpen: (Alert) -> Unit) {
    if (field.buttons.isNotEmpty()) {
        ButtonRow(Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.aboveSection)) {
            field.buttons.forEachIndexed { index, button ->
                HomeButtonView(button, isFirst = index == 0, state, place, frame, onOpen)
            }
        }
    }
}

private const val MOST_ALERTS = 3

private val Situation.ground: FieldState
    get() = when (this) {
        Situation.CRITICAL -> FieldState.CRITICAL
        Situation.ACKNOWLEDGED -> FieldState.CRITICAL_EDGE
        Situation.FAULT -> FieldState.WARNING_EDGE
        Situation.CALM -> FieldState.CALM
        Situation.OLD -> FieldState.OLD
        Situation.UNKNOWN, Situation.LOADING, Situation.EMPTY, Situation.CAMERAS -> FieldState.PLAIN
    }

/** An outage of an old state ends when the app last knew it. */
@Composable
private fun OutagePart(outage: HomeOutage, state: InstallationState, isOld: Boolean, formats: Formats, now: Instant) {
    val home = state.home ?: return
    val at = HomeOutage.at(state, now)
    val end = if (isOld) formats.point(home.at, now) else stringResource(R.string.now)
    val time = { it: Instant -> formats.point(it, now) }
    val line = 20 * LocalDensity.current.fontScale
    val above = Modifier.padding(top = Spacing.side)
    when (outage) {
        is HomeOutage.OfDevices ->
            FailureOrder.of(outage.groups, at, line)?.let { FailureOrderDrawing(it, time, above, end) }

        is HomeOutage.OfTypes -> CountBars(outage.bars(), above)

        is HomeOutage.OfSites -> when (val sites = outage.sites) {
            null -> CountBars(outage.bars(), above)

            else -> {
                SiteOrderDrawing(sites, at, time, above, end)
                outage.more?.let { MoreSites(it) }
            }
        }
    }
}

/** The sites that have no line of their own. */
@Composable
private fun MoreSites(line: FailureLine) = Text(
    stringResource(R.string.more_offline, line.name, line.count),
    Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.small),
    color = LocalTone.current.muted,
    style = TypeScale.detail,
)

@Composable
private fun HomeOutage.bars(): List<CountBar> = lines.map { line ->
    val text = line.whole?.let { stringResource(R.string.part_of, line.count, it) } ?: "%,d".format(line.count)
    CountBar(line.name, line.count, text)
}

@Composable
private fun ButtonRowScope.HomeButtonView(
    button: HomeButton,
    isFirst: Boolean,
    state: InstallationState,
    place: Place,
    frame: Frame,
    onOpen: (Alert) -> Unit,
) {
    val alerts = place.screens.alerts
    val changing by alerts.changing.collectAsState()
    val waiting by alerts.undo.collectAsState()
    val kind = when {
        button == HomeButton.TryAgain || button == HomeButton.CheckAgain -> PillKind.MAIN
        isFirst -> PillKind.ANSWER
        else -> PillKind.SECOND
    }
    val isBusy = when (button) {
        is HomeButton.Acknowledge -> button.alerts.any { it.id in changing }
        is HomeButton.Resolve -> button.alert.id in changing
        HomeButton.TryAgain, HomeButton.CheckAgain -> state.isAsking
        else -> false
    }
    PillButton(
        button.title,
        {
            when (button) {
                is HomeButton.Acknowledge -> alerts.acknowledge(button.alerts, button.hasMore)

                is HomeButton.Open -> onOpen(button.alert)

                is HomeButton.OpenDevice ->
                    button.device.uid?.let { place.screens.openDevice(place.tab, it, button.device.name) }

                is HomeButton.Resolve ->
                    button.alert.id?.let { alerts.change(it, button.alert.title, AlertAction.Resolve) }

                HomeButton.OpenAlerts -> frame.select(Tab.ALERTS)

                HomeButton.TryAgain, HomeButton.CheckAgain -> place.screens.monitor.refresh(place.tab)
            }
        },
        if (isFirst) fills else fits,
        kind,
        isEnabled = button !is HomeButton.Acknowledge || waiting == null,
        isBusy = isBusy,
    )
}

/** The outline of the page before the first answer. */
@Composable
private fun Skeleton() {
    val label = stringResource(R.string.loading)
    val color = LocalPalette.current.selected
    Column(
        Modifier.padding(horizontal = LocalPageSide.current, vertical = 18.dp)
            .clearAndSetSemantics { contentDescription = label },
        Arrangement.spacedBy(10.dp),
    ) {
        for ((width, height) in SKELETON) {
            Box(Modifier.fillMaxWidth(width).height(height).background(color, RoundedCornerShape(Radius.small)))
        }
    }
}

private val SKELETON = listOf(
    0.85f to 34.dp,
    0.6f to 34.dp,
    0.75f to 16.dp,
    0f to 14.dp,
    0.9f to 8.dp,
    0.8f to 8.dp,
    0.7f to 8.dp,
    0.7f to 8.dp,
    0.6f to 8.dp,
)
