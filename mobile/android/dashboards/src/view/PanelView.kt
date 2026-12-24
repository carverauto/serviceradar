package com.serviceradar.mobile.dashboards.view

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.MapData
import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.PanelError
import com.serviceradar.mobile.dashboards.PanelState
import com.serviceradar.mobile.dashboards.Severity

internal const val NO_DATA = "No data"

/** What a panel shows now, apart from its title. */
data class PanelView(
    val body: Body,
    /** A request is under way. The body stays as it is until the answer arrives. */
    val isLoading: Boolean = false,
    /** What the user must know about the data, such as that it is old or that a part is missing. */
    val notes: List<String> = emptyList(),
    val canRetry: Boolean = false,
) {
    sealed interface Body {
        /** There is nothing to show yet. */
        data object Empty : Body

        data class Message(val text: String, val opensInBrowser: Boolean = false) : Body

        /** One value, with a [meter] or a [trend] when the panel has one. */
        data class Figure(
            val text: String,
            val label: String?,
            val detail: String?,
            val status: Severity?,
            val meter: Meter?,
            val trend: LineChart?,
        ) : Body

        data class Chart(val chart: LineChart) : Body

        /** [description] is what a screen reader says before the rows. */
        data class Rows(val rows: List<RowView>, val description: String?) : Body

        data class Map(val map: MapView) : Body
    }

    /** Filled from 0 to 1. [description] is what a screen reader says. */
    data class Meter(val filled: Float, val description: String)

    companion object {
        /** [describe] tells the user why a request failed. */
        fun of(state: PanelState, formats: Formats, describe: (ApiException) -> String): PanelView {
            val result = state.result
            val failure = state.failure?.let(describe)
            if (result == null) {
                val body = failure?.let { Body.Message(it) } ?: Body.Empty
                return PanelView(body, state.loading, canRetry = failure != null)
            }
            val error = result.error
            val data = result.data
            val old = failure?.let { "Data from ${formats.time(result.generatedAt)}. $it" }
            val part = "Only a part of the data is shown.".takeIf { data != null && isTruncated(data) }
            return PanelView(
                body = when {
                    error != null -> Body.Message(error.message)
                    data != null -> body(data, state, formats)
                    else -> Body.Message(NO_DATA)
                },
                isLoading = state.loading,
                notes = listOfNotNull(old, part) +
                    (data as? MapData)?.let { MapView.notes(it, state, formats, describe) }.orEmpty(),
                canRetry = failure != null ||
                    error?.code == PanelError.Code.QUERY_FAILED ||
                    MapView.canRetry(state),
            )
        }
    }
}

private fun isTruncated(data: PanelData): Boolean = when (data) {
    is PanelData.Series -> data.truncated

    is PanelData.Categories -> data.truncated

    is PanelData.StatusList -> data.truncated

    is PanelData.Table -> data.truncated

    is PanelData.Pivot -> data.truncated

    is PanelData.Value, is PanelData.Gauge, is PanelData.Availability, is PanelData.Unsupported -> false

    // Each layer says it by itself.
    is MapData -> false
}

private fun body(data: PanelData, state: PanelState, formats: Formats): PanelView.Body = when (data) {
    is PanelData.Value -> figure(
        // The text says why when there is no value.
        if (data.value == null) data.text else withUnit(data.text, data.unit),
        data.label,
        data.severity,
        trend = data.trend?.let { LineChart.trend(it, data.unit, formats) },
    )

    is PanelData.Gauge -> gauge(data, formats)

    is PanelData.Availability -> availability(data, formats)

    is PanelData.Series -> LineChart.of(data, formats)?.let { PanelView.Body.Chart(it) }
        ?: PanelView.Body.Message(NO_DATA)

    is PanelData.Categories -> list(rows(data), description(data))

    is PanelData.StatusList -> list(rows(data))

    is PanelData.Table -> list(rows(data, formats))

    is PanelData.Pivot -> list(rows(data, formats))

    is MapData -> MapView.body(data, state, formats)

    is PanelData.Unsupported ->
        PanelView.Body.Message("This app cannot show a panel of the type \"${data.kind}\" yet.", opensInBrowser = true)
}

private fun gauge(data: PanelData.Gauge, formats: Formats): PanelView.Body {
    val text = if (data.value == null) data.text else withUnit(data.text, data.unit)
    val (min, max) = listOf(data.min, data.max).map { withUnit(numberText(it), data.unit) }
    val meter = data.fraction?.let { PanelView.Meter(it.toFloat(), "Gauge at $text, from $min to $max.") }
    // Of values that need not be percentages, so without the unit of the gauge.
    val trend = data.trend?.let { LineChart.trend(it, unit = null, formats) }
    return figure(text, data.label, data.severity, "$min to $max", meter, trend)
}

private fun availability(data: PanelData.Availability, formats: Formats): PanelView.Body {
    val (available, total) = data.available to data.total
    val detail = if (available == null || total == null) null else "${numberText(available)} of ${numberText(total)}"
    val filled = data.ratio?.coerceIn(0.0, 1.0)?.toFloat()
    val meter = filled?.let { PanelView.Meter(it, "Availability ${data.text}, from 0% to 100%.") }
    val trend = data.trend?.let { LineChart.trend(it, unit = null, formats) }
    return figure(data.text, data.label, data.severity, detail, meter, trend)
}

private fun figure(
    text: String,
    label: String?,
    severity: Severity?,
    detail: String? = null,
    meter: PanelView.Meter? = null,
    trend: LineChart? = null,
) = PanelView.Body.Figure(text, label, detail, severity, meter, trend)

private fun list(rows: List<RowView>, description: String? = null): PanelView.Body =
    if (rows.isEmpty()) PanelView.Body.Message(NO_DATA) else PanelView.Body.Rows(rows, description)
