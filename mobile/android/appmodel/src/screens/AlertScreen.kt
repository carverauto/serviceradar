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
import com.serviceradar.mobile.explore.REFRESH
import com.serviceradar.mobile.explore.SrqlText
import com.serviceradar.mobile.explore.everySecond
import com.serviceradar.mobile.explore.state.AlertAround
import com.serviceradar.mobile.explore.state.AroundLoader
import com.serviceradar.mobile.explore.state.StateDevice
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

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
    /** The alert as the screen before had it. */
    known: Alert?,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.ALERT_LIST) {
    private val clock = services.clock
    private val loader = AroundLoader(services.srql, clock)
    private val found = MutableStateFlow<AlertAround?>(null)
    private var isWhole = false
    private var asked: Instant? = null
    private var request: Job? = null

    private val query = PartQuery("in:alerts id:${SrqlText.quoted(id)}", 1)
    private val last = MutableStateFlow<AlertResult?>(null)

    /** Empty when the server does not know the alert. */
    val alert = Part(scope, services.clock) {
        services.srql.query(query.text, limit = query.limit).rows.firstOrNull()?.let(::Alert)
    }

    /** How the last action ended. Null while the next one is under way. */
    val result: StateFlow<AlertResult?> = last.asStateFlow()

    internal val current: Alert?
        get() = (alert.state.value as? PartState.Shown)?.value

    /** Its device as the last answer had it. Null when there was none. */
    internal var device: StateDevice? = null
        private set

    /** What was around the alert. Null until the user sees that part of the page. */
    val around: StateFlow<AlertAround?> = found.asStateFlow()

    init {
        known?.let(alert::replace)
    }

    override suspend fun whileShown() {
        alert.show()
        everySecond {
            alert.refreshIfDue()
            if (isWhole && clock.instant() >= (asked?.plus(REFRESH) ?: Instant.MAX)) loadAround()
        }
    }

    /** The user sees the page below the sentence. */
    fun seeWhole() {
        if (isWhole) return
        isWhole = true
        scope.launch {
            alert.state.first { it is PartState.Shown }
            loadAround()
        }
    }

    /** Loads all of the page again. */
    fun refresh() {
        alert.refresh()
        if (isWhole) loadAround()
    }

    private fun loadAround() {
        val alert = current ?: return
        if (request?.isActive == true) return
        asked = clock.instant()
        val before = found.value
        request =
            scope.launch {
                loader.load(alert) { next ->
                    if (before == null || !next.isLoading) device = next.device
                    // Only the first time the parts appear one by one.
                    val isKept = before != null && next.failure != null
                    if (before == null || !next.isLoading) {
                        found.value = if (isKept) before.copy(failure = next.failure) else next
                    }
                }
            }
    }

    internal fun show(result: AlertResult?) {
        last.value = result
    }

    override fun alertChanged(alert: Alert) {
        // A refresh that is under way may still bring the state from before.
        if (alert.id != id) return
        this.alert.replace(current?.let { Alert(alert.mergedInto(it.row)) } ?: alert)
    }

    override fun close() = scope.cancel()
}
