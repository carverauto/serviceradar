package com.serviceradar.mobile.dashboards.view

import com.serviceradar.mobile.dashboards.DashboardVariable
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.VariableType

/** The time ranges to choose from. Null leaves each panel at its own. */
val TIME_RANGES: List<TimeRange?> = listOf<TimeRange?>(null) + TimeRange.entries

val TimeRange?.label: String
    get() = when (this) {
        null -> "Default time"
        TimeRange.LAST_HOUR -> "Last hour"
        TimeRange.LAST_6_HOURS -> "Last 6 hours"
        TimeRange.LAST_24_HOURS -> "Last 24 hours"
        TimeRange.LAST_7_DAYS -> "Last 7 days"
        TimeRange.LAST_30_DAYS -> "Last 30 days"
    }

/** The values to choose from. Empty when the user types one. */
val DashboardVariable.choices: List<String>
    get() = when {
        options.isEmpty() -> if (type == VariableType.BOOLEAN) listOf("true", "false") else emptyList()

        // Otherwise nobody could go back to it.
        defaultValue.isEmpty() && "" !in options -> listOf("") + options

        else -> options
    }

/** What the user reads for one of the choices. A query leaves out a filter without a value. */
fun choiceLabel(value: String): String = value.ifEmpty { "All" }
