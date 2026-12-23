package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.Alert
import java.time.Duration
import java.time.Instant

/** The state in words. */
internal class StateSentence(
    private val state: InstallationState,
    private val home: HomeRound,
    private val formats: Formats,
    private val now: Instant,
) {
    private val scene = Scene(state, home.outage, now)
    private val counts = home.devices
    private val open = state.open?.alerts.orEmpty().filterNot { it.isSnoozed(now) }

    /** Only for critical alerts. */
    private val oldest by lazy { scene.alerts.minBy { it.triggeredAt ?: Instant.MAX } }

    fun field(): HomeField = when {
        scene.alerts.isNotEmpty() -> critical()
        counts == null && state.access.hasDevices -> notCounted()
        scene.offline > 0 -> fault()
        state.open?.alerts.orEmpty().isNotEmpty() -> openAlerts()
        else -> nothingBroken()
    }

    /** "12 devices were offline at Porto", without an end. */
    fun past(): String = when {
        scene.speaksForItself -> oldest.title
        scene.offline > 0 -> outageTitle(wasOrWere(scene.offline))
        counts == null -> if (state.access.hasDevices) NOT_COUNTED else "No alert was critical"
        counts.unknown > 0 -> "${counted(counts.unknown, "device")} ${wasOrWere(counts.unknown)} unknown"
        else -> "No device was offline"
    }

    private fun critical(): HomeField {
        val alerts = scene.alerts
        val title = if (scene.speaksForItself) oldest.title else outageTitle(isOrAre(scene.offline))
        val single = alerts.singleOrNull()?.takeUnless { state.hasMoreCritical }
        val waiting = alerts.filter { it.needsSomebody(now) }
        val canChange = state.access.canChangeAlerts
        return HomeField(
            if (scene.isOwned) HomeField.Situation.ACKNOWLEDGED else HomeField.Situation.CRITICAL,
            title,
            sentences(start(), siteSize(), if (scene.isOwned) owners(alerts) else waiting(waiting.size)),
            listOfNotNull(
                HomeButton.Acknowledge(waiting, state.hasMoreCritical).takeIf { canChange && waiting.isNotEmpty() },
                single?.let { HomeButton.Open(it) } ?: HomeButton.OpenAlerts,
                single?.let { HomeButton.Resolve(it) }.takeIf { canChange && waiting.isEmpty() },
            ),
        )
    }

    private fun start(): String? = when {
        // The older ones are not here.
        state.hasMoreCritical -> null

        scene.speaksForItself -> oldest.triggeredAt?.let { "For ${lengthText(it, now)}." }

        scene.sites.size > 1 -> scene.sites.mapNotNull { site -> scene.since(site)?.let { site to it } }
            .minByOrNull { it.second }?.let { (site, at) -> "First $site, at ${formats.point(at, now)}." }

        scene.isBroad -> null

        scene.sites.isEmpty() && scene.offline > 1 && scene.first.isNotEmpty() -> firstDevices()

        else -> since()
    }

    /** How many alerts nobody has. All that is offline has no common start when they are many. */
    private fun waiting(count: Int): String {
        val first = oldest.triggeredAt?.takeIf { scene.isBroad && !scene.speaksForItself }
            ?.let { ", the first from ${formats.point(it, now)}" }.orEmpty()
        return when {
            state.hasMoreCritical && count == 0 -> "More critical alerts are not acknowledged."
            state.hasMoreCritical -> "More than ${counted(count, "critical alert")} ${isOrAre(count)} not acknowledged."
            count == 1 -> "Not acknowledged."
            else -> "${numberOf(count)} critical alerts are not acknowledged$first."
        }
    }

    /** For the only alert that the sentence is about. */
    private fun answers(alert: Alert) = listOfNotNull(
        HomeButton.Acknowledge(listOf(alert)).takeIf { alert.needsSomebody(now) && state.access.canChangeAlerts },
        HomeButton.Open(alert),
    )

    private fun fault(): HomeField {
        val device = scene.recent.singleOrNull().takeIf { scene.offline == 1 }
        val uids = scene.recent.map { it.uid }.toSet()
        val alerts = open.filter { it.deviceUid != null && it.deviceUid in uids }
        val single = alerts.singleOrNull()
        return HomeField(
            HomeField.Situation.FAULT,
            outageTitle(isOrAre(scene.offline)),
            sentences(
                scene.since?.let { start ->
                    if (Duration.between(start, now) < DAY) {
                        "Since ${formats.time(start)}."
                    } else {
                        "For ${lengthText(start, now)}."
                    }
                },
                online(),
                "Your role does not show alerts.".takeUnless { state.access.hasAlerts },
            ),
            when {
                single != null -> answers(single)
                open.isNotEmpty() -> listOf(HomeButton.OpenAlerts)
                device != null -> listOf(HomeButton.OpenDevice(device))
                else -> emptyList()
            },
        )
    }

    /** Nothing is said about devices that no critical alert is about. */
    private fun notCounted(): HomeField {
        val isOpen = state.open?.alerts.orEmpty().isNotEmpty()
        return HomeField(
            HomeField.Situation.UNKNOWN,
            NOT_COUNTED,
            if (isOpen) "${openWords().replaceFirstChar { it.uppercaseChar() }}." else "No open alerts.",
            if (isOpen) listOf(HomeButton.OpenAlerts) else emptyList(),
        )
    }

    /** "2 warnings are open" */
    private fun openWords(): String {
        val all = state.open?.alerts.orEmpty()
        val noun = if (open.all { it.severityWord == "Warning" }) "warning" else "alert"
        return when {
            open.isEmpty() -> "${counted(all.size, "alert")} ${isOrAre(all.size)} snoozed"
            state.open?.hasMore == true -> "more than ${open.size} alerts are open"
            else -> "${counted(open.size, noun)} ${isOrAre(open.size)} open"
        }
    }

    private fun openAlerts(): HomeField {
        val words = openWords()
        val all = state.open?.takeUnless { it.hasMore }?.alerts.orEmpty()
        val waiting = all.singleOrNull { it.needsSomebody(now) }.takeIf { state.access.canChangeAlerts }
        return HomeField(
            HomeField.Situation.FAULT,
            if (counts == null) words.replaceFirstChar { it.uppercaseChar() } else "No device is offline, $words",
            sentences(online().takeIf { counts != null && counts.unknown > 0 }, missingDevices()),
            when {
                all.size == 1 -> answers(all.single())

                waiting != null ->
                    listOf(HomeButton.Acknowledge(listOf(waiting), isOneOfSeveral = true), HomeButton.OpenAlerts)

                else -> listOf(HomeButton.OpenAlerts)
            },
        )
    }

    /** Green is only for an installation of which all is known and well. */
    private fun nothingBroken(): HomeField {
        val access = state.access
        val alerts = if (access.hasAlerts) "No open alerts." else "Your role does not show alerts."
        return when {
            counts == null -> HomeField(HomeField.Situation.UNKNOWN, "No alert is open", missingDevices())

            counts.unknown > 0 -> HomeField(
                HomeField.Situation.UNKNOWN,
                "${counted(counts.unknown, "device")} ${isOrAre(counts.unknown)} unknown",
                sentences(
                    if (counts.online ==
                        0
                    ) {
                        "$NONE_ONLINE."
                    } else {
                        "${onlineWords(counts)}, none is offline."
                    },
                    alerts,
                ),
            )

            else -> HomeField(
                if (access.hasAlerts) HomeField.Situation.CALM else HomeField.Situation.UNKNOWN,
                if (counts.total == 1) "The device is online" else "All ${numberOf(counts.total)} devices are online",
                alerts,
            )
        }
    }

    /** [verb] is "are" or "were". */
    private fun outageTitle(verb: String): String {
        val place = when (scene.places.size) {
            0 -> ""
            1 -> " at ${scene.places.single()}"
            else -> " at ${scene.places.size} sites"
        }
        val name = scene.recent.singleOrNull()?.name?.takeIf { scene.offline == 1 }
        val subject = name ?: counted(scene.offline, "device")
        return "$subject $verb offline$place"
    }

    private fun since(): String? = scene.since?.let { start ->
        val length = lengthText(start, now)
        if (Duration.between(start, now) < DAY) "Since ${formats.time(start)}, for $length." else "For $length."
    }

    private fun firstDevices(): String? = scene.since?.let { start ->
        val names = scene.first.map { it.name }
        val who = if (names.size <= MOST_NAMES) listed(names) else counted(names.size, "device")
        "$who stopped first, at ${formats.point(start, now)}."
    }

    /** Only where so much is offline that the whole matters. */
    private fun siteSize(): String? {
        val size = scene.sites.singleOrNull()?.let { scene.outage.sizes[it] } ?: return null
        if (counts == null || scene.offline <= StateQueries.MOST_DEVICES) return null
        return "The site has ${numberOf(size)} of your ${numberOf(counts.total)} devices."
    }

    private fun owners(alerts: List<Alert>): String {
        val single = alerts.singleOrNull()
        val mine = alerts.count { it.acknowledgedBy == state.access.email }
        return when {
            single != null -> ownerText(single, state.access.email, formats, now)
            mine == alerts.size -> "You acknowledged $mine alerts."
            alerts.all { it.isAcknowledged } -> "${alerts.size} alerts are acknowledged."
            else -> "${alerts.size} alerts are acknowledged or snoozed."
        }
    }

    private fun onlineWords(counts: DeviceCounts) =
        "${counted(counts.online, "device")} ${isOrAre(counts.online)} online"

    private fun online(): String? = counts?.let {
        val words = if (it.online == 0) NONE_ONLINE else onlineWords(it)
        if (it.unknown > 0) "$words, ${numberOf(it.unknown)} unknown." else "$words."
    }

    private fun missingDevices() = "Your role does not show devices.".takeUnless { state.access.hasDevices }

    private companion object {
        const val MOST_NAMES = 2
        const val NONE_ONLINE = "No device is online"
        const val NOT_COUNTED = "The devices could not be counted"
    }
}

/** Who has the alert: "You acknowledged it at 12:00." or "Not acknowledged." */
internal fun ownerText(alert: Alert, me: String, formats: Formats, now: Instant): String {
    val at = alert.acknowledgedAt?.let { " at ${formats.moment(it, now)}" }.orEmpty()
    val by = alert.acknowledgedBy
    return when {
        alert.isAcknowledged && by == null -> "Acknowledged$at."
        alert.isAcknowledged -> "${if (by == me) "You" else by} acknowledged it$at."
        alert.isSnoozed(now) -> "Snoozed until ${formats.moment(checkNotNull(alert.snoozeUntil), now)}."
        else -> "Not acknowledged."
    }
}
