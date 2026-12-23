package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.lastFailure
import com.serviceradar.mobile.ui.drawing.Sample
import java.time.Instant

/** Something measured over time, and its value at the chosen moment, in the words of the page. */
class MeasureView(
    val title: String,
    val range: TimeRange,
    /** The value with its unit. */
    val text: (Double) -> String,
    state: PartState<*>?,
    /** What was measured, as far as [state] has it. */
    known: List<Sample>,
    /** Null for the last measurement. */
    chosen: Instant?,
    formats: Formats,
    now: Instant,
) {
    /** Null without any answer. */
    val line: MeasureLine? = when (state) {
        is PartState.Shown, PartState.Empty -> MeasureLine(range, known, now)
        else -> null
    }

    /** Null without a measurement at the moment. */
    val sample: Sample? = line?.at(chosen)
    val value: String? = sample?.value?.let(text)

    /** The one that the chart marks. */
    val at: Instant? = chosen ?: sample?.at

    /** "11:42", or "10 Jun, 11:42" for another day. */
    val moment: String? = at?.let { formats.moment(it, now) }

    /** Why the last answer did not come. What was here before it stays. */
    val failure: ApiException? = state?.lastFailure

    val isLoading: Boolean = line == null && failure == null

    /** Instead of a value. */
    val message: String? = when {
        line == null || value != null -> null
        line.samples.isNotEmpty() -> "No measurement"
        failure == null -> "No measurements in this time."
        else -> null
    }
}
