package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.Stale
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
 * The start of the tab Devices: how many there are at each site and in each state, and the list of one of these. With a
 * search or a filter there is only the list.
 */
class DevicesScreen internal constructor(private val services: Services, private val scope: CoroutineScope) :
    Screen(Feature.DEVICE_LIST) {
    private val counted = MutableStateFlow<DevicesTally?>(null)
    private val chosen = MutableStateFlow(DevicesChoice())
    private val rounds = Rounds(scope, services.clock, ::askForAll)
    private val old = MutableStateFlow<Stale?>(null)
    private var isOpen = false
    private var hasAnswer = false
    private var countedAt = Instant.EPOCH

    val filter: ListFilter = ListFilter(ExploreList.DEVICES, ExploreQuery(ExploreList.DEVICES).text, scope, ::load)
    val rows = RowList(services.srql, scope, services.clock)

    /** Null when the devices were not counted. It says nothing about a search or a filter. */
    val tally: StateFlow<DevicesTally?> = counted.asStateFlow()
    val choice: StateFlow<DevicesChoice> = chosen.asStateFlow()
    val isAsking: StateFlow<Boolean> = rounds.isAsking

    /** Why the numbers are not newer. */
    val stale: StateFlow<Stale?> = old.asStateFlow()

    /** The query of the rows. */
    val text: String
        get() {
            val tally = counted.value
            return when {
                tally == null || !filter.state.value.isPlain -> filter.state.value.text
                else -> DevicesQueries.list(tally.segment(chosen.value), chosen.value.site)
            }
        }

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            load()
        }
        everySecond {
            // With more pages the user would lose their place.
            val isShort = rows.state.value.pages.size < 2
            if (!filter.state.value.isPlain) {
                rows.refreshIfDue()
            } else if (isShort) {
                rounds.refreshIfDue()
            }
        }
    }

    fun refresh() = if (filter.state.value.isPlain) rounds.refresh() else rows.refresh()

    /** Repeats what failed. */
    fun retry() = if (rows.state.value.run { pages.isEmpty() || failure == null }) refresh() else rows.retry()

    /** What to say when there is no device. The installation has this [name]. */
    fun emptyText(name: String): String = if (filter.state.value.isPlain) {
        "No devices yet. Open $name on a computer to add the first ones."
    } else {
        ExploreList.DEVICES.emptyText(filter.state.value.query)
    }

    /** Null is all sites. */
    fun chooseSite(site: String?) = choose(DevicesChoice(site))

    fun choose(segment: DevicesSegment) = choose(chosen.value.copy(segment = segment))

    private fun choose(choice: DevicesChoice) {
        val before = text
        chosen.value = choice
        if (text != before) rows.open(text, PAGE_SIZE)
    }

    private fun load() {
        if (filter.state.value.isPlain) {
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
        val isListed = hasAnswer && counted.value == null
        if (isListed) rows.reload(text, PAGE_SIZE)
        val answer = attempt { DevicesQueries.count(services.srql) }
        val failure = answer.exceptionOrNull() as ApiException?
        hasAnswer = true
        if (failure == null) {
            counted.value = answer.getOrNull()
            countedAt = services.clock.instant()
        }
        // Without numbers there is one list, which has its own failure.
        old.value = failure?.takeIf { counted.value != null }?.let { Stale(it, countedAt) }
        if (!isListed || counted.value != null) rows.reload(text, PAGE_SIZE)
        return failure
    }

    override fun close() = scope.cancel()

    private companion object {
        val PAGE_SIZE = ExploreList.DEVICES.pageSize
    }
}
