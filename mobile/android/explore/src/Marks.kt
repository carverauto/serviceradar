package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.numberText
import java.time.Instant
import java.util.Locale

/** A state in one [word]. A null [severity] is shown without a mark. */
data class Mark(val word: String, val severity: Severity? = null) {
    internal companion object {
        val UNKNOWN = Mark("Unknown", Severity.UNKNOWN)
        val ONLINE = Mark("Online", Severity.OK)
        val OFFLINE = Mark("Offline", Severity.CRITICAL)
    }
}

internal fun deviceMark(state: String?): Mark = when (state) {
    "available" -> Mark.ONLINE
    "unavailable" -> Mark.OFFLINE
    else -> Mark.UNKNOWN
}

internal fun alertMark(severity: String?): Mark = when (severity) {
    null -> Mark.UNKNOWN
    "emergency" -> Mark("Emergency", Severity.CRITICAL)
    "critical" -> Mark("Critical", Severity.CRITICAL)
    "warning" -> Mark("Warning", Severity.WARNING)
    "info" -> Mark("Info")
    else -> Mark(severity)
}

private val CRITICAL_WORDS = setOf("fatal", "emergency", "alert", "error", "err", "critical")
private val WARNING_WORDS = setOf("warn", "warning")

/** What senders shorten. */
private val LOG_WORDS = mapOf("warn" to "Warning", "err" to "Error")

internal fun logMark(row: SrqlRow): Mark {
    val text =
        row.text("severity_text")?.trim()?.lowercase(Locale.ROOT)
            ?.removePrefix("severity_number_")?.trimEnd { it in '0'..'9' }?.ifEmpty { null }
    val word = text ?: when (row.long("severity_number")) {
        in 1L..8L -> "debug"
        in 9L..12L -> "info"
        in 13L..16L -> "warn"
        in 17L..20L -> "error"
        in 21L..24L -> "fatal"
        else -> return Mark.UNKNOWN
    }
    val severity = when (word) {
        in CRITICAL_WORDS -> Severity.CRITICAL
        in WARNING_WORDS -> Severity.WARNING
        else -> null
    }
    return Mark(LOG_WORDS[word] ?: word.replaceFirstChar { it.uppercaseChar() }, severity)
}

internal fun eventMark(row: SrqlRow): Mark = when (row.long("severity_id")) {
    0L -> Mark.UNKNOWN
    1L -> Mark("Informational")
    2L -> Mark("Low")
    3L -> Mark("Medium", Severity.WARNING)
    4L -> Mark("High", Severity.CRITICAL)
    5L -> Mark("Critical", Severity.CRITICAL)
    6L -> Mark("Fatal", Severity.CRITICAL)
    else -> row.text("severity")?.let { Mark(it) } ?: Mark.UNKNOWN
}

/** Errors count more than spans. Null when the row says nothing about either. */
internal fun traceMark(row: SrqlRow): Mark? {
    val errors = row.long("error_count") ?: 0
    if (errors > 0) return Mark(counted(errors, "error"), Severity.CRITICAL)
    return row.long("span_count")?.let { Mark(counted(it, "span")) }
}

internal fun interfaceMark(row: SrqlRow): Mark = when (row.long("if_oper_status")) {
    1L -> Mark("Up", Severity.OK)
    2L -> if (row.long("if_admin_status") == 2L) Mark("Disabled") else Mark("Down", Severity.CRITICAL)
    else -> Mark.UNKNOWN
}

/**
 * What the server calls a camera that is available. The text comes from the maker's system, and the server compares
 * it exactly.
 */
val AVAILABLE_CAMERA_STATES = listOf("available", "online", "active", "healthy")

internal fun cameraMark(status: String?): Mark = when (status) {
    null -> Mark.UNKNOWN
    in AVAILABLE_CAMERA_STATES -> Mark.ONLINE
    "unavailable" -> Mark.OFFLINE
    "degraded" -> Mark("Degraded", Severity.WARNING)
    "missing" -> Mark("Missing", Severity.WARNING)
    else -> Mark(status, Severity.UNKNOWN)
}

/** What the user reads about the [status] of an alert, which may be quiet until [snoozeUntil]. */
internal fun alertStatus(status: String?, snoozeUntil: Instant?, formats: Formats, now: Instant): String = when {
    isSnoozed(status, snoozeUntil, now) -> "Snoozed until ${formats.moment(checkNotNull(snoozeUntil), now)}"
    status == null -> "Unknown"
    status == "pending" -> "Pending"
    status == "acknowledged" -> "Acknowledged"
    status == "resolved" -> "Resolved"
    status == "escalated" -> "Escalated"
    status == "suppressed" -> "Suppressed"
    else -> status
}

internal val OPEN_STATES = setOf("pending", "escalated")

internal fun isSnoozed(status: String?, snoozeUntil: Instant?, now: Instant): Boolean =
    status in OPEN_STATES && snoozeUntil != null && snoozeUntil > now

internal fun durationText(millis: Double): String =
    if (millis < 1000) "${numberText(millis)} ms" else "${numberText(millis / 1000)} s"

internal fun counted(number: Long, noun: String): String = if (number == 1L) "1 $noun" else "$number ${noun}s"

/** The speed of an interface from bits per second. 0 counts as missing. */
internal fun speedText(row: SrqlRow): String? {
    val bits = listOf("speed_bps", "if_speed").firstNotNullOfOrNull { name -> row.number(name)?.takeIf { it > 0 } }
        ?: return null
    return if (bits >= 1e9) "${numberText(bits / 1e9)} Gbit/s" else "${numberText(bits / 1e6)} Mbit/s"
}

/** An IPv6 address needs brackets before a port. Null when the address is missing. */
internal fun endpoint(row: SrqlRow, side: String): String? {
    val ip = row.text("${side}_endpoint_ip") ?: return null
    val port = row.text("${side}_endpoint_port") ?: return ip
    return if (':' in ip) "[$ip]:$port" else "$ip:$port"
}
