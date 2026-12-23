package com.serviceradar.mobile.state

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.state.AlertPage
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.AlertHeadline
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.StatusBarOnField
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** An alert: what happened, since when, what else changed at that time, and the answers to it. */
@Composable
fun AlertContent(screen: AlertScreen, place: Place, frame: Frame, modifier: Modifier = Modifier) {
    val state by screen.alert.state.collectAsState()
    val shown = state as? PartState.Shown
    val alert = shown?.value
    val title = alert?.title ?: screen.title.ifEmpty { stringResource(R.string.alert) }
    val back = frame.onBack
    val formats = rememberFormats()
    val list = rememberLazyListState()
    val now = frame.now
    LaunchedEffect(screen) { screen.seeWhole() }
    Column(modifier.fillMaxSize()) {
        Box(Modifier.weight(1f)) {
            RefreshBox(state == PartState.Loading, screen::refresh, Modifier.fillMaxSize()) {
                LazyColumn(Modifier.fillMaxSize(), list, PaddingValues(bottom = Spacing.large)) {
                    if (alert == null) {
                        item(key = "field") { UnknownAlert(title, back) }
                    } else {
                        item(key = "field") { AlertField(screen, alert, place, formats, now, back) }
                    }
                    when (val part = state) {
                        PartState.Loading -> item(key = "loading") { CenteredProgress() }

                        PartState.Empty -> item(key = "missing") { PageText(place.describe(ApiException.NotFound())) }

                        is PartState.Failed ->
                            item(key = "failure") { Notice(place.describe(part.error), screen::refresh) }

                        is PartState.Shown -> {
                            part.failure?.let { item(key = "failure") { Notice(place.describe(it), screen::refresh) } }
                            item(key = "evidence") { AlertEvidence(screen, part.value, place, formats, now) }
                        }
                    }
                }
            }
            PinnedTitle(title, list, back)
        }
        if (alert != null) AlertAnswers(screen, alert, place, formats, now)
    }
    val isRed = alert?.field(now) == FieldState.CRITICAL
    StatusBarOnField(isRed && !frame.isCovered && !list.isPastField)
}

private fun Alert.field(now: Instant): FieldState = when {
    !isOpen -> FieldState.PLAIN
    isCritical -> if (needsSomebody(now)) FieldState.CRITICAL else FieldState.CRITICAL_EDGE
    severity == Severity.WARNING -> FieldState.WARNING_EDGE
    else -> FieldState.PLAIN
}

@Composable
private fun AlertField(
    screen: AlertScreen,
    alert: Alert,
    place: Place,
    formats: Formats,
    now: Instant,
    onBack: (() -> Unit)?,
) {
    val around by screen.around.collectAsState()
    val me = place.areas.state.email
    val page = remember(alert, around, formats, now) { AlertPage.of(alert, around, me, formats, now) }
    StateField(alert.field(now)) {
        PageTop(onBack)
        AlertHeadline(alert.title, page.detail, alert.sign(now), Modifier.padding(top = Spacing.small))
    }
}

@Composable
private fun UnknownAlert(title: String, onBack: (() -> Unit)?) = StateField(FieldState.PLAIN) {
    PageTop(onBack)
    PageTitle(title, Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.small))
}
