package com.serviceradar.mobile.gallery

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.AlertBand
import com.serviceradar.mobile.ui.AlertBar
import com.serviceradar.mobile.ui.AlertHeadline
import com.serviceradar.mobile.ui.AlertRow
import com.serviceradar.mobile.ui.AnswerBar
import com.serviceradar.mobile.ui.AnswerGap
import com.serviceradar.mobile.ui.AnswerStrip
import com.serviceradar.mobile.ui.BrandMark
import com.serviceradar.mobile.ui.ButtonRow
import com.serviceradar.mobile.ui.FieldState
import com.serviceradar.mobile.ui.LimitChart
import com.serviceradar.mobile.ui.PillButton
import com.serviceradar.mobile.ui.PillKind
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SmallLine
import com.serviceradar.mobile.ui.StateField
import com.serviceradar.mobile.ui.TimeScoreDrawing
import com.serviceradar.mobile.ui.UndoStrip
import com.serviceradar.mobile.ui.drawing.AlertAnswer
import com.serviceradar.mobile.ui.drawing.AlertSign
import com.serviceradar.mobile.ui.drawing.AlertStage
import com.serviceradar.mobile.ui.drawing.Limit
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import com.serviceradar.mobile.ui.drawing.TimeWindow
import java.time.ZoneOffset
import kotlin.math.roundToInt

@Composable
internal fun AlertPart() {
    StateField(FieldState.CRITICAL) {
        AlertHeadline(
            "core-sw-01 is offline",
            "Critical, at Harbor West, for 17 min. Escalated at 02:20, not acknowledged.",
            AlertSign.CRITICAL,
            Modifier.statusBarsPadding().padding(top = Spacing.medium),
        )
    }
    Samples.score?.let {
        TimeScoreDrawing(it, Samples::time, Modifier.padding(top = Spacing.medium), ZoneOffset.UTC)
    }
    AnswerBar(AlertStage.OPEN, {}) { close -> DropdownMenuItem({ Text("Resolve") }, close) }
    EventsPart()
}

@Composable
internal fun LimitPart() {
    StateField(FieldState.WARNING_EDGE) {
        AlertHeadline(
            "db-02 disk is 88% full",
            "Warning, at Old Town. You acknowledged it at 23:05.",
            AlertSign.WARNING,
            Modifier.statusBarsPadding().padding(top = Spacing.medium),
        )
    }
    LimitDrawing.of(Samples.disk, Limit(85.0), Samples.now)?.let { LimitChart(it, ::percent, Samples::time) }
    SectionHeader("Below the limit, with a gap")
    LimitDrawing.of(Samples.battery, Limit(20.0, Limit.Side.BELOW), Samples.now)
        ?.let { LimitChart(it, ::percent, Samples::time) }
    SectionHeader("No limit")
    LimitDrawing.of(Samples.link, null, Samples.now)
        ?.let { LimitChart(it, { value -> "${value.roundToInt()} Mbit/s" }, Samples::time) }
}

private fun percent(value: Double) = "${value.roundToInt()}%"

@Composable
internal fun AlertsPart() {
    val hour = TimeWindow(Samples.at(25, 31), Samples.now)
    AlertBand(
        "core-sw-01 is offline",
        "Harbor West, with 11 more devices, for 17 min",
        Modifier.statusBarsPadding(),
        drawing = {
            val gaps = listOf(AnswerGap(Samples.at(26, 14), null))
            AnswerStrip(gaps, hour, Modifier.fillMaxWidth().padding(start = Spacing.side))
        },
    ) {
        PillButton("Acknowledge", {}, fills, PillKind.ANSWER)
        PillButton("Open", {}, fits)
    }
    SectionHeader("Also not acknowledged")
    AlertRow(AlertSign.WARNING, "wan-2 at Mill Street is at 91%", "Limit 85%", "5 min", {}) {
        SmallLine(Samples.link, limit = Limit(85.0))
    }
    AlertRow(AlertSign.CRITICAL, "cam-gate-2 is offline", "Old Town", "39 min", {}) {
        val unknown = AnswerGap(Samples.at(25, 36), Samples.at(25, 44), isUnknown = true)
        AnswerStrip(listOf(unknown, AnswerGap(Samples.at(25, 52), null)), hour, Modifier.width(84.dp))
    }
    AlertRow(AlertSign.SNOOZED, "label-svc answers in 900 ms", "Until 08:00", "48 min", {})
    AlertRow(AlertSign.RESOLVED, "ap-lobby-03 is online again", "Mill Street", "01:10", {})
    AlertRow(AlertSign.INFO, "New device core-sw-02", "Harbor West", "3 h", {})
}

@Composable
internal fun BarsPart() {
    Column(Modifier.statusBarsPadding(), Arrangement.spacedBy(Spacing.medium)) {
        AlertBar("12 offline at Harbor West", "17 min, not acknowledged", {}, {})
        AlertBar("12 offline at Harbor West", "17 min, not acknowledged", {}, {}, isBusy = true)
        UndoStrip(3, 4, {}, Modifier.padding(horizontal = Spacing.side))
        AnswerBar(AlertStage.OPEN, {}) { close -> DropdownMenuItem({ Text("Resolve") }, close) }
        AnswerBar(AlertStage.OPEN, {}, busy = AlertAnswer.ACKNOWLEDGE) {}
        AnswerBar(AlertStage.ACKNOWLEDGED, {}) {}
        AnswerBar(AlertStage.SNOOZED, {}, isEnabled = false) {}
    }
}

@Composable
internal fun ButtonsPart() {
    for (state in listOf(FieldState.PLAIN, FieldState.CRITICAL, FieldState.CALM)) {
        StateField(state) {
            Column(Modifier.statusBarsPadding().padding(Spacing.side), Arrangement.spacedBy(10.dp)) {
                PillButton("Connect", {}, Modifier.fillMaxWidth(), PillKind.MAIN)
                ButtonRow {
                    PillButton("Acknowledge", {}, fills, PillKind.ANSWER)
                    PillButton("Open", {}, fits)
                }
                ButtonRow {
                    PillButton("Connecting", {}, fills, PillKind.MAIN, isBusy = true)
                    PillButton("Off", {}, fits, PillKind.MAIN, isEnabled = false)
                }
            }
        }
    }
    var isTurned by remember { mutableStateOf(false) }
    val turn by animateFloatAsState(if (isTurned) 360f else 0f, tween(1400), label = "mark")
    Row(Modifier.padding(Spacing.side), Arrangement.spacedBy(Spacing.medium)) {
        BrandMark(size = 120.dp, turn = turn)
        PillButton("Turn", { isTurned = !isTurned })
    }
}
