package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.state.ResolveQuestion
import com.serviceradar.mobile.explore.state.StateDevice
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** Several alerts that are acknowledged in so many [seconds], unless the user takes it back. */
data class WaitingAlerts(val alerts: List<Alert>, val seconds: Int)

/** What the user does with alerts, on whichever screen. It goes on when they leave the screen. */
class AlertChanges internal constructor(
    private val services: Services,
    private val monitor: StateMonitor,
    private val scope: CoroutineScope,
    /** Goes on when the user leaves the installation, because the server takes no acknowledgement twice. */
    private val sending: CoroutineScope,
    /** All that are open. */
    private val screens: () -> List<Screen>,
) {
    private val acting = MutableStateFlow(emptySet<String>())
    private val unseen = MutableStateFlow<AlertResult?>(null)
    private val waiting = MutableStateFlow<WaitingAlerts?>(null)
    private val asking = MutableStateFlow<ResolveQuestion?>(null)
    private val requests = mutableSetOf<Job>()
    private var countdown: Job? = null

    /** The IDs of the alerts that an action is changing. */
    val changing: StateFlow<Set<String>> = acting.asStateFlow()

    /** How an action ended when no screen of the alert can say it. */
    val result: StateFlow<AlertResult?> = unseen.asStateFlow()

    /** The server takes no acknowledgement back, so the app waits before it sends several. */
    val undo: StateFlow<WaitingAlerts?> = waiting.asStateFlow()

    /** Null when nothing is asked. */
    val question: StateFlow<ResolveQuestion?> = asking.asStateFlow()

    /**
     * Sends [action] once. How it ended is on every screen of the alert, or in [result] when the user has left
     * them. Asks first before it resolves the alert of a device that is not known to be online.
     */
    fun change(id: String, title: String, action: AlertAction) {
        if (id in acting.value) return
        val doubt = if (action == AlertAction.Resolve) question(id, title) else null
        if (doubt == null) start(id, title, action) else asking.value = doubt
    }

    /** The answer to the [question]. */
    fun answer(isYes: Boolean) {
        val question = asking.value ?: return
        asking.value = null
        if (isYes) start(question.alertId, question.alertTitle, AlertAction.Resolve)
    }

    /** [hasMore] when the server has more like them, for which the app asks then. */
    fun acknowledge(alerts: List<Alert>, hasMore: Boolean = false) {
        if (waiting.value != null) return
        alerts.singleOrNull()?.let { return change(it.id.orEmpty(), it.title, AlertAction.Acknowledge) }
        countdown =
            scope.launch {
                for (seconds in UNDO_SECONDS downTo 1) {
                    waiting.value = WaitingAlerts(alerts, seconds)
                    delay(SECOND_MILLIS)
                }
                waiting.value = null
                alerts.forEach { start(it.id.orEmpty(), it.title, AlertAction.Acknowledge)?.join() }
                if (hasMore) monitor.askForMore()
            }
    }

    fun takeBack() {
        countdown?.cancel()
        waiting.value = null
    }

    fun dismissResult() {
        unseen.value = null
    }

    /** The user leaves the installation. Returns the changes that the server has not answered yet. */
    internal fun leave(): List<Job> {
        sendWaiting()
        return requests.toList()
    }

    /** The user leaves the app, which the system may then end. */
    internal fun sendWaiting() {
        val alerts = waiting.value?.alerts ?: return
        takeBack()
        // Each request is on its way when this returns.
        alerts.forEach { start(it.id.orEmpty(), it.title, AlertAction.Acknowledge, CoroutineStart.UNDISPATCHED) }
    }

    /** Null while an action is changing the alert already. */
    private fun start(
        id: String,
        title: String,
        action: AlertAction,
        start: CoroutineStart = CoroutineStart.DEFAULT,
    ): Job? {
        if (id in acting.value) return null
        acting.update { it + id }
        val before = pages(id)
        before.forEach { it.show(null) }
        return scope.launch(start = start) { send(id, title, action, isOnPage = before.isNotEmpty()) }
    }

    private suspend fun send(id: String, title: String, action: AlertAction, isOnPage: Boolean) {
        val request = sending.async(start = CoroutineStart.UNDISPATCHED) {
            attempt { services.alerts.change(id, action) }
        }
        requests += request
        val answer = request.await()
        requests -= request
        // The answer can arrive although the user has signed out.
        scope.ensureActive()
        answer.onSuccess { change ->
            monitor.changed(change.alert)
            screens().forEach { it.alertChanged(change.alert) }
        }
        val result = AlertResult(title, action, answer, services.clock.instant())
        val shown = pages(id)
        shown.forEach { it.show(result) }
        // Home and Alerts show by themselves that it was done.
        val isQuiet = !isOnPage && answer.getOrNull()?.applied == true
        if (shown.isEmpty() && !isQuiet) unseen.value = result
        acting.update { it - id }
    }

    private fun question(id: String, title: String): ResolveQuestion? {
        val state = monitor.state.value
        val pages = pages(id)
        val uid = (
            pages.firstNotNullOfOrNull { it.current } ?: state.open?.alerts?.find { it.id == id }
                ?: devicePages().firstNotNullOfOrNull { page -> page.openAlerts().find { it.id == id } }
            )?.deviceUid
            ?: return null
        val page = devicePages().find { it.device?.let(::StateDevice)?.uid == uid }
        val device = pages.firstNotNullOfOrNull { it.device } ?: page?.device?.let(::StateDevice)
            ?: state.alertDevices[uid]
        val offline = pages.firstNotNullOfOrNull { it.around.value?.site?.offline }
            ?: (page?.site as? PartState.Shown)?.value?.offline
            ?: device?.site?.let { state.home?.outage?.bySite?.get(it) }
        return ResolveQuestion.of(id, title, device, offline)
    }

    private fun devicePages(): List<DevicePage> = screens().filterIsInstance<DeviceScreen>().map { it.page.value }

    private fun pages(id: String) = screens().filterIsInstance<AlertScreen>().filter { it.id == id }

    private companion object {
        const val UNDO_SECONDS = 5
        const val SECOND_MILLIS = 1_000L
    }
}
