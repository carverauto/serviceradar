package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.device.Traffic
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** One interface, as its [row] says. Only its traffic asks the server. */
class InterfaceScreen internal constructor(
    val uid: String,
    val row: SrqlRow,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    val title = InterfaceView.title(row)
    private val chosen = MutableStateFlow(TimeRange.LAST_24_HOURS)
    val time: StateFlow<TimeRange> = chosen.asStateFlow()

    /** The rows for both directions. It is empty without rows, and null when nothing says which counters belong to it. */
    val traffic: Part<List<SrqlRow>>? = InterfaceView.index(row)?.let { index ->
        Part(scope, services.clock) {
            val (text, limit) = Traffic.query(uid, index, time.value)
            services.srql.query(text, limit = limit).rows.ifEmpty { null }
        }
    }

    fun choose(time: TimeRange) {
        if (time == chosen.value) return
        chosen.value = time
        traffic?.restart()
    }

    override fun close() = scope.cancel()
}
