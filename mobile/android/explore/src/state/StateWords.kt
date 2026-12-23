package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.ui.drawing.durationText
import java.time.Duration
import java.time.Instant
import java.util.Locale

// The iOS app says the same.

/** "1,940" */
fun numberOf(count: Int): String = "%,d".format(Locale.ENGLISH, count)

/** "1 device" or "12 devices". */
internal fun counted(count: Int, noun: String): String = if (count == 1) "1 $noun" else "${numberOf(count)} ${noun}s"

internal fun isOrAre(count: Int): String = if (count == 1) "is" else "are"

internal fun wasOrWere(count: Int): String = if (count == 1) "was" else "were"

/** "12 of 31" */
internal fun offlineText(counts: DeviceCounts): String = "${numberOf(counts.offline)} of ${numberOf(counts.total)}"

/** "12 of 31 devices are offline at Porto". Null when none is. */
internal fun siteText(counts: DeviceCounts, site: String?): String? = if (counts.offline == 0 || site == null) {
    null
} else {
    "${offlineText(counts)} devices ${isOrAre(counts.offline)} offline at $site"
}

/** "a", "a and b" or "a, b and c". */
internal fun listed(items: List<String>): String =
    if (items.size < 2) items.joinToString() else items.dropLast(1).joinToString() + " and " + items.last()

/** "17 min". A clock of the phone that is late makes no negative time. */
internal fun lengthText(from: Instant, to: Instant): String =
    durationText(maxOf(Duration.ZERO, Duration.between(from, to)))

internal val DAY: Duration = Duration.ofDays(1)

/** The parts of a sentence, or null when there is none. */
internal fun sentences(vararg parts: String?): String? = parts.filterNotNull().joinToString(" ").ifEmpty { null }

/** What the app calls several devices of a type. A type without a word of its own is "devices". */
internal fun typeWord(type: String?): String = TYPES[type?.lowercase(Locale.ROOT)?.replace('_', ' ')] ?: "devices"

private val TYPES = mapOf(
    "access point" to "access points",
    "camera" to "cameras",
    "desktop" to "desktops",
    "firewall" to "firewalls",
    "hub" to "hubs",
    "laptop" to "laptops",
    "load balancer" to "load balancers",
    "phone" to "phones",
    "printer" to "printers",
    "router" to "routers",
    "server" to "servers",
    "switch" to "switches",
    "tablet" to "tablets",
    "ups" to "UPS",
)
