package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.AlertChange
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.SrqlText
import com.serviceradar.mobile.explore.everySecond
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** How an [action] on an alert ended. */
class AlertResult internal constructor(
    /** The title of the alert. */
    val title: String,
    private val action: AlertAction,
    private val answer: Result<AlertChange>,
    private val time: Instant,
) {
    /** What the user reads. [installation] is its name. */
    fun message(installation: String, formats: Formats): String = answer.fold(
        { it.message(action, formats, time) },
        {
            val error = it as ApiException
            action.failure(error, installation, error.message(installation))
        },
    )
}

class AlertScreen internal constructor(
    val id: String,
    /** What to show until the alert is here. */
    val title: String,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.ALERT_LIST) {
    private val query = PartQuery("in:alerts id:${SrqlText.quoted(id)}", 1)
    private val last = MutableStateFlow<AlertResult?>(null)

    /** Empty when the server does not know the alert. */
    val alert = Part(scope, services.clock) {
        services.srql.query(query.text, limit = query.limit).rows.firstOrNull()?.let(::Alert)
    }

    /** How the last action ended. Null while the next one is under way. */
    val result: StateFlow<AlertResult?> = last.asStateFlow()

    override suspend fun whileShown() {
        alert.show()
        everySecond(alert::refreshIfDue)
    }

    internal fun show(result: AlertResult?) {
        last.value = result
    }

    override fun alertChanged(alert: Alert) {
        // A refresh that is under way may still bring the state from before.
        if (alert.id != id) return
        val known = (this.alert.state.value as? PartState.Shown)?.value
        this.alert.replace(known?.let { Alert(alert.mergedInto(it.row)) } ?: alert)
    }

    override fun close() = scope.cancel()
}
