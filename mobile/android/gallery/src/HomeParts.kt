package com.serviceradar.mobile.gallery

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.BrandMark
import com.serviceradar.mobile.ui.ButtonRow
import com.serviceradar.mobile.ui.DayLanesDrawing
import com.serviceradar.mobile.ui.EventItem
import com.serviceradar.mobile.ui.EventList
import com.serviceradar.mobile.ui.FailureOrderDrawing
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.PillKind
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SiteOrderDrawing
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.Verdict
import com.serviceradar.mobile.ui.drawing.AlertSign
import com.serviceradar.mobile.ui.drawing.EventMark
import com.serviceradar.mobile.ui.drawing.FailedGroup
import com.serviceradar.mobile.ui.drawing.FailureOrder
import com.serviceradar.mobile.ui.drawing.FailureStep
import com.serviceradar.mobile.ui.drawing.Trouble
import java.time.Duration
import java.time.ZoneOffset

@Composable
private fun Top(isOnField: Boolean) {
    Row(
        Modifier.statusBarsPadding().padding(horizontal = Spacing.side).height(56.dp),
        Arrangement.spacedBy(10.dp),
        Alignment.CenterVertically,
    ) {
        BrandMark(isOnField = isOnField)
        Text("noc.example.com", style = TypeScale.label)
    }
}

/** Acknowledge makes the red run out. */
@Composable
internal fun HomePart() {
    var state by remember { mutableStateOf(FieldState.CRITICAL) }
    StateField(state) {
        val isOpen = state == FieldState.CRITICAL
        Top(isOnField = isOpen)
        Verdict(
            "12 devices are offline at Harbor West",
            if (isOpen) "Since 02:14, for 17 min. Not acknowledged." else "For 18 min. You acknowledged it at 02:32.",
        )
        FailureOrder.of(Samples.failure, Samples.now)?.let {
            FailureOrderDrawing(it, Samples::time, Modifier.padding(vertical = 20.dp))
        }
        ButtonRow(Modifier.padding(horizontal = Spacing.side)) {
            PillButton("Acknowledge", { state = FieldState.CRITICAL_EDGE }, fills, PillKind.ANSWER)
            PillButton("Open", { state = FieldState.CRITICAL }, fits)
        }
    }
    EventsPart()
}

@Composable
internal fun SitesPart() {
    StateField(FieldState.CRITICAL) {
        Top(isOnField = true)
        Verdict("71 devices are offline at 3 sites", "First Harbor West, at 02:09. None is acknowledged.")
        SiteOrderDrawing(Samples.sites, Samples.now, Samples::time, Modifier.padding(vertical = 20.dp))
        ButtonRow(Modifier.padding(horizontal = Spacing.side)) {
            PillButton("Acknowledge all 3", {}, fills, PillKind.ANSWER, isBusy = true)
            PillButton("Open", {}, fits)
        }
    }
    EventsPart()
}

@Composable
internal fun CalmPart() {
    StateField(FieldState.CALM) {
        Top(isOnField = true)
        Verdict("All 214 devices are online", "No open alerts. Last change at 01:10, at Mill Street.")
        DayLanesDrawing(Samples.day, Samples::time, Modifier.padding(top = 26.dp), ZoneOffset.UTC)
    }
    SectionHeader("Last 24 hours") { TextButton({}) { Text("Edit") } }
    DayLanesDrawing(Samples.oneDay, Samples::time, zone = ZoneOffset.UTC)
    SectionHeader("On the canvas")
    DayLanesDrawing(Samples.day, Samples::time, zone = ZoneOffset.UTC)
}

@Composable
internal fun TypesPart() {
    StateField(FieldState.CRITICAL_EDGE) {
        Top(isOnField = false)
        Verdict("251 devices are offline at Harbor West", "For 21 min. Kim Lee has it.")
        FailureOrder.of(Samples.largeFailure, Samples.now)?.let {
            FailureOrderDrawing(it, Samples::time, Modifier.padding(top = 20.dp))
        }
    }
    SectionHeader("Sites on the canvas")
    SiteOrderDrawing(Samples.sites, Samples.now, Samples::time)
}

@Composable
internal fun SmallPart(isOld: Boolean) {
    StateField(if (isOld) FieldState.OLD else FieldState.WARNING_EDGE) {
        Top(isOnField = false)
        Verdict("ap-lobby-03 is offline at Mill Street", "For 40 min. Not acknowledged.", isSmall = true)
        val group = FailedGroup("mill-street-lobby-access-point-03", listOf(FailureStep(Samples.at(25, 51), 1)))
        FailureOrder.of(listOf(group), Samples.now)?.let {
            FailureOrderDrawing(it, Samples::time, Modifier.padding(top = 20.dp))
        }
    }
    EventsPart()
}

@Composable
internal fun EventsPart() {
    SectionHeader("Last 12 hours")
    EventList(events, onOpen = {})
    Spacer(Modifier.height(Spacing.large))
}

private val warning = EventMark.Open(Trouble.WARNING)

private val events = listOf(
    EventItem("1", "02:32", "You acknowledged Harbor West", "18 min after the outage began", EventMark.Action),
    EventItem("2", "02:26", "wan-2 at Mill Street is at 91%", "Above 85% for 5 min", warning, AlertSign.WARNING),
    EventItem(
        "3",
        "02:14",
        "12 devices offline at Harbor West",
        "core-sw-01 and ups-02 first",
        EventMark.Open(Trouble.CRITICAL),
        AlertSign.CRITICAL,
    ),
    EventItem(
        "4",
        "01:52",
        "ups-02 is on battery",
        "Harbor West, 22 min before the outage, with a second line that needs more room",
        warning,
        AlertSign.WARNING,
    ),
    EventItem(
        "5",
        "00:52",
        "4 devices were offline at Mill Street",
        "For 18 min",
        EventMark.Over(Duration.ofMinutes(18)),
    ),
    EventItem("6", "23:05", "db-02 disk is 88% full", "Old Town, limit 85%", warning, AlertSign.WARNING),
)
