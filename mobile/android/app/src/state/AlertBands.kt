package com.serviceradar.mobile.state

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.state.AlertBand
import com.serviceradar.mobile.explore.state.AlertsOverview
import com.serviceradar.mobile.explore.state.HomeButton
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.AlertBand as Band
import com.serviceradar.mobile.ui.AlertBandList
import com.serviceradar.mobile.ui.AnswerGap
import com.serviceradar.mobile.ui.AnswerStrip
import com.serviceradar.mobile.ui.ButtonRow
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.LocalTone
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.PillKind
import com.serviceradar.mobile.ui.SignMark
import com.serviceradar.mobile.ui.drawing.AlertSign
import com.serviceradar.mobile.ui.drawing.TimeWindow
import java.time.Duration
import java.time.Instant

/** The critical alerts that nobody has, and one [button] for all of them. */
@Composable
internal fun RedBands(
    bands: List<AlertBand>,
    button: HomeButton.Acknowledge?,
    place: Place,
    formats: Formats,
    now: Instant,
    onOpen: (Alert) -> Unit,
) {
    val single = bands.singleOrNull()
    if (single != null) return RedBand(single, place, formats, now) { onOpen(single.alert) }
    val alerts = place.screens.alerts
    val changing by alerts.changing.collectAsState()
    val waiting by alerts.undo.collectAsState()
    val action: (@Composable () -> Unit)? = button?.let {
        {
            ButtonRow {
                PillButton(
                    it.title,
                    { alerts.acknowledge(it.alerts, it.hasMore) },
                    fills,
                    PillKind.ANSWER,
                    isEnabled = waiting == null,
                    isBusy = it.alerts.any { alert -> alert.id in changing },
                )
            }
        }
    }
    AlertBandList(bands.map { it.alert.title to it.detail }, { onOpen(bands[it].alert) }, action)
}

@Composable
private fun RedBand(band: AlertBand, place: Place, formats: Formats, now: Instant, onOpen: () -> Unit) {
    val alerts = place.screens.alerts
    val changing by alerts.changing.collectAsState()
    val waiting by alerts.undo.collectAsState()
    val id = band.alert.id
    val strip: (@Composable () -> Unit)? = band.offlineSince?.let { since -> { OfflineStrip(since, formats, now) } }
    Band(band.alert.title, band.detail, drawing = strip) {
        val mayChange = place.areas.canChangeAlerts && id != null
        if (id != null && mayChange) {
            PillButton(
                AlertAction.Kind.ACKNOWLEDGE.label,
                { alerts.change(id, band.alert.title, AlertAction.Acknowledge) },
                fills,
                PillKind.ANSWER,
                isEnabled = waiting?.alerts?.none { it.id == id } != false,
                isBusy = id in changing,
            )
        }
        PillButton(stringResource(R.string.open_alert), onOpen, if (mayChange) fits else fills)
    }
}

/** Its device answered until then. The strip runs off the screen, because it still does not answer. */
@Composable
private fun OfflineStrip(since: Instant, formats: Formats, now: Instant) {
    // The time before it takes about a third.
    val length = maxOf(Duration.ofHours(1), Duration.between(since, now).multipliedBy(3).dividedBy(2))
    val window = TimeWindow(now - length, now)
    val words = stringResource(R.string.offline_since, formats.point(since, now))
    val side = LocalPageSide.current
    Column(
        Modifier.padding(start = side).clearAndSetSemantics { contentDescription = words },
        Arrangement.spacedBy(6.dp),
    ) {
        AnswerStrip(listOf(AnswerGap(since, to = null)), window, Modifier.fillMaxWidth())
        Row {
            val color = LocalTone.current.muted
            Text(formats.point(window.start, now), Modifier.weight(1f), color = color, style = TypeScale.caption)
            Text(stringResource(R.string.now), Modifier.padding(end = side), color = color, style = TypeScale.caption)
        }
    }
}

/** The numbers of the server, when it has more alerts than the app. */
@Composable
internal fun AlertCounts(counts: List<AlertsOverview.Count>) {
    val palette = LocalPalette.current
    ButtonRow(Modifier.padding(horizontal = LocalPageSide.current, vertical = Spacing.small)) {
        for (count in counts) {
            Column(
                fills.background(palette.selected, RoundedCornerShape(Radius.control))
                    .padding(horizontal = 12.dp, vertical = 10.dp).semantics(mergeDescendants = true) {},
                Arrangement.spacedBy(2.dp),
            ) {
                Text("%,d".format(count.count), color = palette.ink, style = TypeScale.figure)
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    SignMark(count.sign, Modifier.clearAndSetSemantics {}, size = 15.dp)
                    Text(count.severity, color = palette.ink, style = TypeScale.caption)
                }
            }
        }
    }
}

private val AlertsOverview.Count.sign: AlertSign
    get() = AlertSign.entries.firstOrNull { it.word == severity } ?: AlertSign.INFO
