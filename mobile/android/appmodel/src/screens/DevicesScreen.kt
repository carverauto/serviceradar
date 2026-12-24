package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.Stale
import com.serviceradar.mobile.explore.device.DeviceGroup
import com.serviceradar.mobile.explore.device.DevicesChoice
import com.serviceradar.mobile.explore.device.DevicesQueries
import com.serviceradar.mobile.explore.device.DevicesSegment
import com.serviceradar.mobile.explore.device.DevicesTally
import com.serviceradar.mobile.explore.everySecond
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * The start of the tab Devices: how many there are at each site, and the devices that are online, offline or all of
 * them. With a search or a filter there is only the list.
 */
class DevicesScreen internal constructor(private val services: Services, private val scope: CoroutineScope) :
    Screen(Feature.DEVICE_LIST) {
    private val counted = MutableStateFlow<DevicesTally?>(null)
    private val chosen = MutableStateFlow(DevicesChoice())
    private val rounds = Rounds(scope, services.clock, ::askForAll)
    private val old = MutableStateFlow<Stale?>(null)
    private var isOpen = false
    private var hasAnswer = false

    /** The user may not see devices, and each list would say the same. The last answer to the numbers says so. */
    private var isRefused = false
    private var countedAt = Instant.EPOCH

    val filter: ListFilter = ListFilter(ExploreList.DEVICES, ExploreQuery(ExploreList.DEVICES).text, scope, ::load)
    val rows = RowList(services.srql, scope, services.clock)

    /** Null when the devices were not counted. It says nothing about a search or a filter. */
    val tally: StateFlow<DevicesTally?> = counted.asStateFlow()

    /** It stays while the app runs. */
    val choice: StateFlow<DevicesChoice> = chosen.asStateFlow()
    val isAsking: StateFlow<Boolean> = rounds.isAsking

    /** Why the numbers are not newer. */
    val stale: StateFlow<Stale?> = old.asStateFlow()

    /** The query of the rows. */
    val text: String
        get() = if (isPlain) DevicesQueries.list(segment, chosen.value.site) else filter.state.value.text

    /** The segment that is shown. */
    val segment: DevicesSegment
        get() = chosen.value.shown(counted.value)

    /**
     * What the user can choose from, with the numbers that are known. Empty when there is nothing to choose from. It
     * changes only together with [rows], [tally], [choice] or [isAsking].
     */
    val segments: Map<DevicesSegment, Int?>
        get() {
            val hasNone = hasNoDevices || counted.value?.counts?.total == 0
            if (!isPlain || !hasAnswer || hasNone || isRefused) return emptyMap()
            return DevicesSegment.entries.associateWith { counted.value?.count(it, chosen.value.site) }
        }

    /** The server answered that there is no device. Without numbers only the list of all devices can say so. */
    val hasNoDevices: Boolean
        get() {
            val state = rows.state.value
            val isWhole = state.pages.isNotEmpty() && !state.hasMore
            val isAll = segment == DevicesSegment.ALL && chosen.value.site == null
            val saysNone = counted.value?.let { it.counts.total == 0 } ?: (isAll && isWhole)
            return isPlain && saysNone && state.pages.all { it.result.rows.isEmpty() }
        }

    /** With more pages the user would lose their place, so that only the numbers are asked for. */
    private val keepsPlace: Boolean
        get() = rounds.isAutomatic && rows.state.value.pages.size > 1

    private val isPlain: Boolean
        get() = filter.state.value.isPlain

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            load()
        }
        everySecond { if (isPlain) rounds.refreshIfDue() else rows.refreshIfDue() }
    }

    fun refresh() = if (isPlain) rounds.refresh() else rows.refresh()

    /** Repeats what failed. */
    fun retry() = if (rows.state.value.run { pages.isEmpty() || failure == null }) refresh() else rows.retry()

    /** What to say when the list has no device. The installation has this [name]. */
    fun emptyText(name: String): String = if (isPlain) {
        segment.emptyText(chosen.value.site) ?: "No devices yet. Open $name on a computer to add the first ones."
    } else {
        ExploreList.DEVICES.emptyText(filter.state.value.query)
    }

    /** The rows with their titles. [isWhole] when they are all there are. */
    fun groups(rows: List<ExploreRow>, isWhole: Boolean, formats: Formats, now: Instant): List<DeviceGroup> =
        if (isPlain) {
            DeviceGroup.of(segment, rows, isWhole, chosen.value.site, formats, now)
        } else {
            DeviceGroup.byState(rows, formats, now)
        }

    /** Null is all sites. The segment stays. */
    fun chooseSite(site: String?) = choose(chosen.value.copy(site = site))

    fun choose(segment: DevicesSegment) = choose(chosen.value.copy(segment = segment))

    private fun choose(choice: DevicesChoice) {
        val before = text
        chosen.value = choice
        if (text != before) rows.open(text, PAGE_SIZE)
    }

    private fun load() {
        if (isPlain) {
            rounds.start()
        } else {
            rounds.stop()
            old.value = null
            rows.open(text, PAGE_SIZE)
        }
    }

    /** First the numbers, because they say which list to ask for. */
    private suspend fun askForAll(): ApiException? {
        // The numbers did not come the last time, and need not now.
        val listed = text.takeIf { hasAnswer && counted.value == null && !keepsPlace }
        listed?.let { rows.reload(it, PAGE_SIZE) }
        val answer = attempt { DevicesQueries.count(services.srql) }
        val failure = answer.exceptionOrNull() as ApiException?
        hasAnswer = true
        if (failure == null) {
            val newer = answer.getOrNull()
            chosen.value = chosen.value.after(counted.value, newer)
            counted.value = newer
            countedAt = services.clock.instant()
        }
        isRefused = failure is ApiException.Forbidden && counted.value == null
        // Without numbers there is one list, which has its own failure.
        old.value = failure?.takeIf { counted.value != null }?.let { Stale(it, countedAt) }
        val isKept = keepsPlace && text == rows.query
        if (text != listed && !isKept) rows.reload(text, PAGE_SIZE)
        return failure
    }

    override fun close() = scope.cancel()

    private companion object {
        val PAGE_SIZE = ExploreList.DEVICES.pageSize
    }
}
