package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.text
import java.time.Instant

// What a line of a list says about an alert below its title. The iOS app says the same.

/** For how long it is there, as in "17 min". */
fun Alert.age(now: Instant): String = triggeredAt?.let { lengthText(it, now) }.orEmpty()

/** "Limit 85%, not acknowledged". [me] is the email of the user. */
fun Alert.stateText(me: String, formats: Formats, now: Instant): String {
    val owner = ownerText(this, me, formats, now).dropLast(1)
    val limit = limitText() ?: return owner
    // A name keeps its first letter.
    val isName = isAcknowledged && acknowledgedBy != null && acknowledgedBy != me
    return "$limit, ${if (isName) owner else owner.replaceFirstChar { it.lowercaseChar() }}"
}

/** In a list whose groups say who has it. */
fun Alert.lineText(me: String, formats: Formats, now: Instant): String {
    if (isSnoozed(now)) return "Until ${formats.moment(checkNotNull(snoozeUntil), now)}"
    val about = limitText() ?: summary()
    // Most email addresses have the same server.
    val person = acknowledgedBy?.takeIf { isAcknowledged && it != me }?.substringBefore('@')
    return listOfNotNull(person, about).joinToString(", ").ifEmpty { severityWord.orEmpty() }
}

/** For a list of what is over: "Resolved after 12 min". */
fun Alert.endText(): String {
    val length = triggeredAt?.let { start -> resolvedAt?.let { lengthText(start, it) } }
    return if (length == null) "Resolved" else "Resolved after $length"
}

/** The first line of what it says beyond its title. Null when that is the title again, perhaps with more or less words. */
fun Alert.summary(): String? = row.text("description")?.lineSequence()?.map { it.trim() }
    ?.firstOrNull { it.isNotEmpty() }
    ?.takeUnless { it.startsWith(title, ignoreCase = true) || title.startsWith(it, ignoreCase = true) }

/** Null for a value without a unit, which says nothing in a list. */
private fun Alert.limitText(): String? {
    val name = row.text("metric_name")?.takeIf(::isPercent) ?: return null
    return row.number("threshold_value")?.let { "Limit ${metricText(name, it)}" }
}

/** The open alerts without the snoozed ones, the most severe first. */
fun InstallationState.openAlerts(now: Instant): List<Alert> = open?.alerts.orEmpty().filterNot { it.isSnoozed(now) }
