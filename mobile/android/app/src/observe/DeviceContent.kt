package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.state.AnswersTo
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.state.PageTop
import com.serviceradar.mobile.state.PinnedTitle
import com.serviceradar.mobile.state.RefreshBox
import com.serviceradar.mobile.state.openAlert
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.Frame
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.NameText
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.WholeText
import com.serviceradar.mobile.ui.drawing.withWholeUnits
import com.serviceradar.mobile.ui.isLargeText
import com.serviceradar.mobile.ui.rememberFormats

/** A device: whether it answers and since when, and only the parts for which there is something to show. */
@Composable
fun DeviceContent(screen: DeviceScreen, place: Place, frame: Frame, modifier: Modifier = Modifier) {
    val page by screen.page.collectAsState()
    val formats = rememberFormats()
    val now = frame.now
    val list = rememberLazyListState()
    val view = remember(page, formats, now) { page.view(formats, now) }
    val name = page.name ?: screen.title.ifEmpty { stringResource(R.string.device) }
    val sections = remember(page, now) { page.sections(now) }
    val parts = DeviceParts(screen, page, place, formats, now)
    val alert = page.alertToAnswer()?.takeIf { place.areas.canChangeAlerts }
    Column(modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.weight(1f)) {
            val isWide = maxWidth >= TWO_COLUMNS && !isLargeText()
            RefreshBox(page.isLoading, screen::refresh, Modifier.fillMaxSize()) {
                LazyColumn(Modifier.fillMaxSize(), list, PaddingValues(bottom = Spacing.large)) {
                    item(key = "field") { DeviceField(name, view, page.isOffline, frame.onBack) }
                    when (val identity = page.identity) {
                        PartState.Loading -> item(key = "loading") { CenteredProgress() }

                        PartState.Empty ->
                            item(key = "missing") { PageText(place.describe(ApiException.NotFound())) }

                        is PartState.Failed ->
                            item(key = "failure") { Notice(place.describe(identity.error), screen::refresh) }

                        is PartState.Shown -> {
                            identity.failure?.let {
                                item(key = "failure") { Notice(place.describe(it), screen::refresh) }
                            }
                            item(key = "site") { parts.Site() }
                            // What is still on its way comes before the parts that are always there.
                            val (parted, last) = sections.entries.partition { it.key < DeviceSection.RELATED }
                            if (isWide) {
                                item(key = "parts") { InTwoColumns(parted) { parts.Section(it.key, it.value) } }
                            } else {
                                for ((section, hasFailed) in parted) {
                                    item(key = section) { parts.Section(section, hasFailed) }
                                }
                            }
                            if (page.isLoading) item(key = "loading") { CenteredProgress() }
                            if (isWide) {
                                item(key = "last") { InTwoColumns(last) { parts.Section(it.key, it.value) } }
                            } else {
                                for ((section) in last) item(key = section) { parts.Section(section) }
                            }
                        }
                    }
                }
            }
            PinnedTitle(name, list, frame.onBack)
        }
        alert?.id?.let { id ->
            AnswersTo(
                alert,
                id,
                name,
                place,
                formats,
                now,
                caption = alert.title,
                onOpen = { place.screens.openAlert(place.tab, id, alert.title) },
            )
        }
    }
}

/** Wide enough for two parts beside each other. */
private val TWO_COLUMNS = 640.dp

/** The first of the [parts] on the left, the second on the right, and so on. */
@Composable
private fun <T> InTwoColumns(parts: List<T>, part: @Composable (T) -> Unit) = Row {
    for (side in 0..1) {
        Column(Modifier.weight(1f)) { parts.filterIndexed { index, _ -> index % 2 == side }.forEach { part(it) } }
    }
}

/** The name, the state and where the device is. A device that is offline has a red edge. */
@Composable
private fun DeviceField(name: String, view: DeviceView?, isOffline: Boolean, onBack: (() -> Unit)?) =
    StateField(if (isOffline) FieldState.CRITICAL_EDGE else FieldState.PLAIN) {
        PageTop(onBack)
        val inner = Modifier.padding(horizontal = LocalPageSide.current)
        Column(inner.semantics(mergeDescendants = true) { heading() }, Arrangement.spacedBy(Spacing.small)) {
            WholeText(name, style = TypeScale.alertTitle)
            view?.let { StateLine(it) }
        }
    }

@Composable
private fun StateLine(view: DeviceView) {
    val palette = LocalPalette.current
    val isOffline = view.state == DeviceState.OFFLINE
    val red = palette.status(Status.CRITICAL).foreground
    val state = SpanStyle(color = if (isOffline) red else palette.ink, fontWeight = FontWeight.Bold)
    val words = remember(view, state) {
        buildAnnotatedString {
            withStyle(state) { append(view.state.word) }
            append(view.sentence.removePrefix(view.state.word).withWholeUnits)
            view.place?.let { append(", ${it.replaceFirstChar(Char::lowercaseChar)}") }
        }
    }
    val line = @Composable {
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(words, color = palette.muted, style = TypeScale.body)
            view.note?.let { Text(it, color = palette.ink, style = TypeScale.body) }
        }
    }
    if (isLargeText()) return line()
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        DeviceSign(view.state)
        line()
    }
}
