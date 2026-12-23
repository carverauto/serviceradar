package com.serviceradar.mobile.video

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.SelectableDates
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TimeInput
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.LocalPalette
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** Recordings are looked at second by second, which the times of the other screens leave out. */
internal class RecordingTimes(private val zone: ZoneId, locale: Locale) {
    private val time = DateTimeFormatter.ofLocalizedTime(FormatStyle.MEDIUM).withLocale(locale).withZone(zone)
    private val date = DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale)

    fun second(at: Instant): String = time.format(at)

    fun day(day: LocalDate): String = date.format(day)
}

@Composable
internal fun rememberTimes(zone: ZoneId): RecordingTimes {
    val locale = LocalConfiguration.current.locales[0]
    return remember(zone, locale) { RecordingTimes(zone, locale) }
}

/** "today", "yesterday" or the date. */
@Composable
internal fun dayName(day: Recordings.Day): String {
    val today = LocalDate.now(day.zone)
    return when (day.date) {
        today -> stringResource(R.string.today)
        today.minusDays(1) -> stringResource(R.string.yesterday)
        else -> rememberTimes(day.zone).day(day.date)
    }
}

/** The day before and after, and any other up to today. */
@Composable
internal fun DayChoice(day: Recordings.Day, onChoose: (Recordings.Day) -> Unit, modifier: Modifier = Modifier) {
    var isOpen by rememberSaveable { mutableStateOf(false) }
    val today = LocalDate.now(day.zone)
    val name = dayName(day).replaceFirstChar(Char::uppercaseChar)
    val label = stringResource(R.string.choice, stringResource(R.string.day), name)
    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        IconButton({ onChoose(day.copy(date = day.date.minusDays(1))) }) {
            Icon(painterResource(R.drawable.ic_previous_day), stringResource(R.string.previous_day))
        }
        TextButton(
            { isOpen = true },
            Modifier.weight(1f, fill = false).semantics { contentDescription = label },
            contentPadding = PaddingValues(horizontal = Spacing.xsmall),
        ) { Text(name, color = LocalPalette.current.brand, style = TypeScale.label) }
        IconButton({ onChoose(day.copy(date = day.date.plusDays(1))) }, enabled = day.date < today) {
            Icon(painterResource(R.drawable.ic_next_day), stringResource(R.string.next_day))
        }
    }
    if (isOpen) DayDialog(day, today, onChoose, onClose = { isOpen = false })
}

/** The calendar counts its days in UTC, whatever the zone of the phone. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DayDialog(day: Recordings.Day, today: LocalDate, onChoose: (Recordings.Day) -> Unit, onClose: () -> Unit) {
    val state = rememberDatePickerState(
        initialSelectedDateMillis = day.date.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli(),
        selectableDates = object : SelectableDates {
            override fun isSelectableDate(utcTimeMillis: Long) = dateOf(utcTimeMillis) <= today

            override fun isSelectableYear(year: Int) = year <= today.year
        },
    )
    DatePickerDialog(
        onDismissRequest = onClose,
        confirmButton = {
            TextButton({
                state.selectedDateMillis?.let { onChoose(day.copy(date = dateOf(it))) }
                onClose()
            }) { Text(stringResource(R.string.ok)) }
        },
        dismissButton = { TextButton(onClose) { Text(stringResource(R.string.cancel)) } },
    ) { DatePicker(state, Modifier.verticalScroll(rememberScrollState())) }
}

private fun dateOf(utcMillis: Long): LocalDate = Instant.ofEpochMilli(utcMillis).atZone(ZoneOffset.UTC).toLocalDate()

/** Goes to a time to the minute, which a finger on the timeline cannot do. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TimeChoice(day: Recordings.Day, at: Instant, onJump: (Instant) -> Unit) {
    var isOpen by rememberSaveable { mutableStateOf(false) }
    TextButton({ isOpen = true }, contentPadding = PaddingValues(horizontal = 0.dp)) {
        Text(stringResource(R.string.go_to_time), color = LocalPalette.current.brand, style = TypeScale.label)
    }
    if (!isOpen) return

    val start = remember { at.atZone(day.zone) }
    val state = rememberTimePickerState(start.hour, start.minute)
    val close = { isOpen = false }
    AlertDialog(
        onDismissRequest = close,
        confirmButton = {
            TextButton({
                close()
                onJump(day.at(state.hour, state.minute, near = at))
            }) { Text(stringResource(R.string.ok)) }
        },
        dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
        title = { Text(stringResource(R.string.go_to_time)) },
        text = { TimeInput(state, Modifier.verticalScroll(rememberScrollState())) },
    )
}
