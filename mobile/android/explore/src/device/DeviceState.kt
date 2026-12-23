package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.explore.firstOf
import com.serviceradar.mobile.explore.nested
import com.serviceradar.mobile.explore.text

/** Whether a device answers, in the order of the lists. A device that was never checked is [UNKNOWN]. */
enum class DeviceState(private val code: String, val word: String) {
    OFFLINE("unavailable", "Offline"),
    UNKNOWN("unknown", "Unknown"),
    ONLINE("available", "Online"),
    ;

    companion object {
        /** From the [code] of the server. */
        fun of(code: String?): DeviceState = entries.find { it.code == code } ?: UNKNOWN

        internal fun of(row: SrqlRow): DeviceState = of(row.text("availability_state"))
    }
}

/** The name without the domain behind it: `core-sw-01`, and not `core-sw-01.example.com`. */
internal fun shortName(row: SrqlRow): String {
    val name = row.text("name")
    val isShort = name != null && row.text("hostname")?.startsWith("$name.") == true
    return (if (isShort) name else row.firstOf("hostname", "name", "ip", "uid")) ?: NO_VALUE
}

/** "Switch at Porto". Null when neither is known. */
internal fun placeText(row: SrqlRow, hasSite: Boolean = true): String? =
    listOfNotNull(row.text("device_type"), row.nested("tags").text("site")?.takeIf { hasSite }?.let { "at $it" })
        .joinToString(" ").replaceFirstChar { it.uppercaseChar() }.ifEmpty { null }
