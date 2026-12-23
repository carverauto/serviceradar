package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.REFRESH
import com.serviceradar.mobile.explore.everySecond
import com.serviceradar.mobile.explore.state.InstallationState
import com.serviceradar.mobile.explore.state.StateAccess
import com.serviceradar.mobile.explore.state.StateLoader
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * Keeps the state of the installation that Home, Alerts, the badge and the red bar share. One round of questions
 * runs at a time.
 *
 * Call it only from the thread that [scope] runs on.
 */
class StateMonitor internal constructor(
    private val services: Services,
    private val scope: CoroutineScope,
    access: StateAccess,
) {
    /** What a round asks for. The other tabs show the badge and the red bar. */
    private enum class Need { HOME, ALERTS, BADGE }

    private val loader = StateLoader(services.srql, services.clock)
    private val current = MutableStateFlow(InstallationState(access))
    private val asked = mutableMapOf<Need, Instant>()

    /** Changes that a round under way may not know yet. */
    private val changed = mutableListOf<Alert>()
    private var watched: Need? = null
    private var round: Job? = null
    private var pauseUntil = Instant.MIN

    val state: StateFlow<InstallationState> = current.asStateFlow()

    /** Runs while the user sees the [tab]. */
    suspend fun watch(tab: Tab): Nothing {
        watched = tab.need
        try {
            everySecond(::askIfDue)
        } finally {
            watched = null
        }
    }

    /** The user wants to know it now. */
    fun refresh(tab: Tab) = ask(tab.need, isPull = true)

    /** The user has dealt with all alerts that the app had, and the server has more. */
    internal fun askForMore() = watched?.let { ask(it, isPull = true) }

    /** What the server answered to a change of an alert. */
    internal fun changed(alert: Alert) {
        changed += alert
        current.update { it.with(alert) }
    }

    /** The rights of the user, which can change. */
    internal fun allow(access: StateAccess) {
        if (access == current.value.access) return
        round?.cancel()
        round = null
        asked.clear()
        current.value = InstallationState(access)
        askIfDue()
    }

    private val Tab.need: Need
        get() = when (this) {
            Tab.HOME -> Need.HOME
            Tab.ALERTS -> Need.ALERTS
            else -> Need.BADGE
        }

    private fun askIfDue() {
        val need = watched ?: return
        val now = services.clock.instant()
        val due = asked[need]?.plus(REFRESH) ?: Instant.MIN
        if (now >= maxOf(due, pauseUntil)) ask(need, isPull = false)
    }

    private fun ask(need: Need, isPull: Boolean) {
        val access = current.value.access
        val isAllowed = access.hasAlerts || (need == Need.HOME && access.hasDevices)
        if (!isAllowed || round?.isActive == true) return
        asked[need] = services.clock.instant()
        changed.clear()
        current.update { it.copy(isAsking = true) }
        round =
            scope.launch {
                val before = current.value
                val answer = attempt {
                    when (need) {
                        Need.HOME -> loader.home(before)
                        Need.ALERTS -> loader.alerts(before, isPull)
                        Need.BADGE -> loader.badge(before)
                    }
                }
                // The answer can arrive although the user has signed out.
                ensureActive()
                round = null
                answer.fold(
                    { next ->
                        current.value = changed.fold(next.copy(isAsking = false)) { state, it -> state.with(it) }
                    },
                    { failed(it as ApiException) },
                )
                askIfDue()
            }
    }

    private fun failed(error: ApiException) {
        (error as? ApiException.ServerUnavailable)?.retryAfterSeconds?.let {
            pauseUntil = services.clock.instant().plusSeconds(it)
        }
        current.update { it.copy(isAsking = false, failure = error) }
    }
}
