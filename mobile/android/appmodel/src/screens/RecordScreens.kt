package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.TraceQueries
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel

/** A log, an event, a metric or a flow. Its [row] has everything there is to know. */
class RecordScreen internal constructor(val list: ExploreList, val row: SrqlRow) : Screen(list.feature)

/** A trace and its spans. */
class TraceScreen internal constructor(
    val id: String,
    /** The row of the list. Null when the user came from somewhere else. */
    private val summary: SrqlRow?,
    /** When the row happened that the user came from. */
    private val at: Instant?,
    private val services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.TRACES) {
    /** Without a [summary] only the spans are stored. */
    class Trace(val summary: SrqlRow?, val spans: SrqlResult)

    val trace = Part(scope, services.clock) { load().takeIf { it.summary != null || it.spans.rows.isNotEmpty() } }

    /** Of a span. */
    val details = Details<RowView>()

    override suspend fun whileShown() = trace.show()

    /** The query for the logs of the trace. */
    fun logs(now: Instant): String = TraceQueries.logs(id, summary, at, now)

    private suspend fun load(): Trace {
        val whole = TraceQueries.summary(id, at)
        val summary = summary ?: services.srql.query(whole.text, limit = whole.limit).rows.firstOrNull()
        val (text, limit) = TraceQueries.spans(id, summary, at)
        return Trace(summary, services.srql.query(text, limit = limit))
    }

    override fun close() = scope.cancel()
}
