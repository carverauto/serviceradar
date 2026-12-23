package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.everySecond
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel

/** The rows of a list, with the chips and the search field that make its query. */
class ListScreen internal constructor(
    val list: ExploreList,
    text: String,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(list.feature) {
    private var isOpen = false

    val filter: ListFilter = ListFilter(list, text, scope, ::load)
    val rows = RowList(services.srql, scope, services.clock)

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            load()
        }
        everySecond(rows::refreshIfDue)
    }

    private fun load() = rows.open(filter.state.value.text, list.pageSize)

    override fun alertChanged(alert: Alert) {
        if (list == ExploreList.ALERTS) rows.change(alert::mergedInto)
    }

    override fun close() = scope.cancel()
}

/** The answer to a query that no list can show. It stays as it is until the user pulls. */
class ResultScreen internal constructor(val text: String, services: Services, private val scope: CoroutineScope) :
    Screen(Feature.QUERY_EDITOR) {
    val rows = RowList(services.srql, scope, services.clock)
    val details = Details<RowView>()
    private var isOpen = false

    override suspend fun whileShown() {
        if (isOpen) return
        isOpen = true
        rows.open(text, PAGE_SIZE)
    }

    override fun close() = scope.cancel()

    private companion object {
        const val PAGE_SIZE = 100
    }
}

internal val ExploreList.feature: Feature
    get() = when (this) {
        ExploreList.DEVICES -> Feature.DEVICE_LIST
        ExploreList.ALERTS -> Feature.ALERT_LIST
        ExploreList.LOGS -> Feature.LOGS
        ExploreList.EVENTS -> Feature.EVENTS
        ExploreList.TRACES -> Feature.TRACES
        ExploreList.METRICS -> Feature.METRICS
        ExploreList.FLOWS -> Feature.FLOWS
    }
