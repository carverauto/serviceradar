package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.everySecond
import com.serviceradar.mobile.explore.state.AlertSegment
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest

/** Who has which alert. The open and the snoozed ones are in the state that all tabs share. */
class AlertsScreen internal constructor(services: Services, private val scope: CoroutineScope) :
    Screen(Feature.ALERT_OVERVIEW) {
    private val current = MutableStateFlow(AlertSegment.OPEN)
    private var isOpen = false

    val segment: StateFlow<AlertSegment> = current.asStateFlow()

    /** The alerts that were resolved. */
    val resolved = RowList(services.srql, scope, services.clock)

    override suspend fun whileShown() = current.collectLatest {
        if (it == AlertSegment.RESOLVED) keepResolvedFresh()
    }

    /** Runs while the user sees some of [resolved]. */
    suspend fun keepResolvedFresh(): Nothing {
        if (!isOpen) {
            isOpen = true
            resolved.open(RESOLVED, ExploreList.ALERTS.pageSize)
        }
        everySecond(resolved::refreshIfDue)
    }

    fun choose(segment: AlertSegment) {
        current.value = segment
    }

    override fun alertChanged(alert: Alert) = resolved.change(alert::mergedInto)

    override fun close() = scope.cancel()

    companion object {
        /** The filterable list has the same query, so that it goes on from here. */
        val RESOLVED: String = ExploreQuery(ExploreList.ALERTS).let { query ->
            query.choosing(query.list.groups.single { it.title == "Status" }, "Resolved").text
        }
    }
}
