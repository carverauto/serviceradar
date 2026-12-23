package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.device.MeasureView
import com.serviceradar.mobile.explore.device.Traffic
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What the user looks at. A null [at] is the last measurement. */
data class TrafficChoice(
    val direction: Traffic = Traffic.IN,
    val range: TimeRange = TimeRange.LAST_24_HOURS,
    val at: Instant? = null,
)

/** One port, as its [row] says. Only its traffic asks the server. */
class InterfaceScreen internal constructor(
    val uid: String,
    val row: SrqlRow,
    /** The row is from before the device went offline. */
    val isOffline: Boolean,
    /** The user may see what was measured. */
    hasMetrics: Boolean,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    val title = InterfaceView.title(row)
    private val chosen = MutableStateFlow(TrafficChoice())
    val choice: StateFlow<TrafficChoice> = chosen.asStateFlow()

    /** The rows for both directions. It is empty without rows, and null when nothing says which counters belong to it. */
    val traffic: Part<List<SrqlRow>>? = InterfaceView.index(row)?.takeIf { hasMetrics }?.let { index ->
        Part(scope, services.clock) {
            val (text, limit) = Traffic.query(uid, index, chosen.value.range)
            services.srql.query(text, limit = limit).rows.ifEmpty { null }
        }
    }

    override suspend fun whileShown() = traffic?.show() ?: Unit

    fun choose(direction: Traffic) {
        chosen.value = chosen.value.copy(direction = direction)
    }

    /** The moment is the last one of the new time then. */
    fun choose(range: TimeRange) {
        if (range == chosen.value.range) return
        chosen.value = chosen.value.copy(range = range, at = null)
        traffic?.restart()
    }

    fun choose(moment: Instant) {
        chosen.value = chosen.value.copy(at = moment)
    }

    override fun close() = scope.cancel()

    companion object {
        /** The [choice] in the answer that [state] has. */
        fun view(state: PartState<List<SrqlRow>>, choice: TrafficChoice, formats: Formats, now: Instant): MeasureView {
            val (direction, range, at) = choice
            val rows = (state as? PartState.Shown)?.value.orEmpty()
            return MeasureView(direction.title, range, Traffic::text, state, direction.samples(rows), at, formats, now)
        }
    }
}
