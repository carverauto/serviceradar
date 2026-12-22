package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import java.time.Clock
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** The [result] always belongs to the inputs in use. A [failure] is about the last request. */
data class PanelState(val result: PanelResult? = null, val loading: Boolean = false, val failure: ApiException? = null)

/** [panels] has one entry for each panel, by its id. */
data class OpenDashboardState(val inputs: PanelInputs, val panels: Map<String, PanelState>)

/**
 * A dashboard on the screen: its variables, its time range and the data of its panels.
 *
 * It loads nothing until [reload] or [keepFresh]. Call it only from the thread that [scope] runs on.
 */
class OpenDashboard(
    val dashboard: Dashboard,
    private val api: DashboardsApi,
    private val scope: CoroutineScope,
    private val clock: Clock = Clock.systemUTC(),
) {
    private val current =
        MutableStateFlow(
            OpenDashboardState(
                PanelInputs(
                    folderId = dashboard.folder?.id,
                    variables = dashboard.variables.associate { it.name to it.defaultValue },
                    time = null,
                ),
                dashboard.panels.associate { it.id to PanelState() },
            ),
        )
    private val requests = mutableMapOf<String, Job>()

    /** When each panel is loaded again without the user. A panel that was never loaded is missing. */
    private val due = mutableMapOf<String, Instant>()

    val state: StateFlow<OpenDashboardState> = current.asStateFlow()

    /** Does nothing for a variable the dashboard does not have. */
    fun setVariable(name: String, value: String) {
        val inputs = current.value.inputs
        if (name in inputs.variables) change(inputs.copy(variables = inputs.variables + (name to value)))
    }

    /** Null goes back to the time range of each panel's own query. */
    fun setTimeRange(range: TimeRange?) = change(current.value.inputs.copy(time = range))

    /**
     * Loads each panel when its refresh time has come. The caller cancels it while nobody
     * sees the dashboard, and what became due meanwhile is loaded on the next call.
     */
    suspend fun keepFresh(): Nothing {
        while (true) {
            for (panel in dashboard.panels) if (isDue(panel)) reload(panel.id)
            delay(CHECK_MILLIS)
        }
    }

    private fun isDue(panel: Panel): Boolean {
        val due = due[panel.id] ?: return true
        return panel.refreshSeconds != null && clock.instant() >= due
    }

    /** Loads every panel again. */
    fun reload() = current.value.panels.keys.forEach(::reload)

    /** Loads one panel again. The old data stays until the answer arrives. */
    fun reload(panelId: String) {
        val inputs = current.value.inputs
        val panel = current.value.panels[panelId] ?: return
        val refreshSeconds = dashboard.panels.first { it.id == panelId }.refreshSeconds ?: 0
        due[panelId] = clock.instant().plusSeconds(refreshSeconds.toLong())
        if (panel.loading) return
        update(panelId, panel.copy(loading = true, failure = null))
        requests[panelId] =
            scope.launch {
                val answer = attempt { api.panel(dashboard.id, panelId, inputs) }
                // The answer can arrive although the request was cancelled.
                ensureActive()
                val pause = (answer.exceptionOrNull() as? ApiException.ServerUnavailable)?.retryAfterSeconds
                if (pause != null) due[panelId] = maxOf(due.getValue(panelId), clock.instant().plusSeconds(pause))
                update(
                    panelId,
                    answer.fold(
                        onSuccess = { PanelState(it) },
                        onFailure = { PanelState(panel.result, failure = it as ApiException) },
                    ),
                )
            }
    }

    /** Data for the inputs before would be misleading, so it goes at once. */
    private fun change(inputs: PanelInputs) {
        if (inputs == current.value.inputs) return
        requests.values.forEach { it.cancel() }
        current.value = OpenDashboardState(inputs, current.value.panels.mapValues { PanelState() })
        reload()
    }

    private fun update(panelId: String, panel: PanelState) {
        val state = current.value
        current.value = state.copy(panels = state.panels + (panelId to panel))
    }

    private companion object {
        /** The server gives refresh times in whole seconds. */
        const val CHECK_MILLIS = 1_000L
    }
}
