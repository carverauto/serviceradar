package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.explore.Alert
import java.time.Duration
import java.time.Instant

/**
 * What the sentence of Home is about. The critical [alerts] that nobody has come first, then those that somebody has.
 * Without any, all offline devices count.
 */
internal class Scene(private val state: InstallationState, val outage: Outage, private val now: Instant) {
    private val critical = state.open?.alerts.orEmpty().filter { it.isCritical }
    private val unowned = state.unownedCritical(now)

    val isOwned: Boolean = unowned.isEmpty() && !state.hasMoreCritical
    val alerts: List<Alert> = unowned.ifEmpty { critical }

    /** The offline devices of the alerts. */
    private val alertDevices: List<StateDevice> =
        alerts.mapNotNull { state.alertDevices[it.deviceUid] }.filter { it.isOffline }.distinctBy { it.uid }

    /**
     * The app does not have all critical alerts, or not the devices of all of them. Then the sentence is about all
     * offline devices.
     */
    val isBroad: Boolean = state.hasMoreCritical ||
        alerts.mapNotNull { it.deviceUid }.distinct().size > StateQueries.MOST_ALERT_DEVICES

    /** An alert that is about no offline device speaks for itself. */
    val speaksForItself: Boolean =
        alerts.isNotEmpty() && (alertDevices.isEmpty() || (isBroad && state.home?.devices == null))

    private val isAllNamed = outage.bySite.values.sum() == state.home?.devices?.offline

    /** The sites of the alerts, in the order of the server. Empty when the devices have no site. */
    val sites: List<String> = when {
        !isBroad -> alertDevices.mapNotNull {
            it.site
        }.toSet().let { found -> outage.bySite.keys.filter { it in found } }

        isAllNamed -> outage.bySite.keys.toList()

        else -> emptyList()
    }

    /** How many devices are offline there, since whenever. */
    private val all: Int = if (sites.isEmpty() || isBroad) {
        state.home?.devices?.offline ?: alertDevices.size
    } else {
        sites.sumOf(outage.bySite::getValue)
    }

    /** The devices of the place, as far as they are known. */
    private val devices: List<StateDevice> = outage.devices.ifEmpty { alertDevices }

    /** Devices that are offline for days are not part of what happened now, unless a critical alert is about one. */
    val recent: List<StateDevice>
    val longer: List<StateDevice>

    init {
        val (old, new) = devices.partition { it.isLong() }
        // Without all devices nobody knows how many of them stopped now.
        val isDivided = outage.devices.size == all && new.isNotEmpty() && alertDevices.none { it.isLong() }
        recent = if (isDivided) new else devices
        longer = if (isDivided) old else emptyList()
    }

    /** How many devices the sentence is about. The time that it gives holds for the same ones. */
    val offline: Int = if (longer.isEmpty()) all else recent.size

    /** What the sentence can name as its place. A place that holds for some of the devices only is not named. */
    val places: List<String> = when {
        sites.isNotEmpty() -> sites
        longer.isNotEmpty() -> recent.map { it.site }.takeIf { null !in it }.orEmpty().filterNotNull().distinct()
        isAllNamed -> outage.bySite.keys.toList()
        else -> emptyList()
    }

    /** The sites that stopped first, in the order of the server. There is room for no more of them. */
    val drawnSites: List<String>
        get() = sites.sortedBy { since(it) ?: Instant.MAX }.take(StateQueries.MOST_SITES).toSet()
            .let { drawn -> sites.filter { it in drawn } }

    val since: Instant? = recent.mapNotNull { it.changedAt }.minOrNull()

    /** The first devices that stopped, by name. */
    val first: List<StateDevice> = since?.let { start ->
        recent.filter { it.changedAt?.minute() == start.minute() }.sortedBy { it.name }
    }.orEmpty()

    /** When the devices of an alert at [site] stopped. Null when others there can have been earlier. */
    fun since(site: String): Instant? =
        alertDevices.filter { it.site == site && !isBroad }.mapNotNull { it.changedAt }.minOrNull()

    private fun StateDevice.isLong() = changedAt?.let { Duration.between(it, now) >= DAY } == true
}

internal fun Instant.minute(): Long = Math.floorDiv(epochSecond, 60L)
