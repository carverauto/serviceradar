package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import java.time.Clock
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** [panels] has one entry for each panel, by its id. */
data class OpenDashboardState(val inputs: PanelInputs, val panels: Map<String, PanelState>)

/**
 * A dashboard on the screen: its variables, its time range and the data of its panels.
 *
 * It loads nothing until [reload] or [keepFresh]. Call it only from the thread that [scope] runs on.
 * It calls [onPanelGone] when the server no longer has a panel, because somebody changed the dashboard.
 */
class OpenDashboard(
    val dashboard: Dashboard,
    private val api: DashboardsApi,
    private val scope: CoroutineScope,
    private val clock: Clock = Clock.systemUTC(),
    private val onPanelGone: () -> Unit = {},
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
    private var isClosed = false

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

    /**
     * Frees the rows of all maps, which can take much memory. For use when the dashboard leaves the
     * screen; [keepFresh] loads them again.
     */
    fun dropMaps() {
        for (panel in dashboard.panels.filter { it.isMap }) {
            requests.remove(panel.id)?.cancel()
            due -= panel.id
            update(panel.id, PanelState())
        }
    }

    /**
     * Stops every request, and loads nothing more. For use when the dashboard is gone, or when another
     * definition of it takes its place.
     */
    fun close() {
        isClosed = true
        requests.values.forEach { it.cancel() }
        requests.clear()
    }

    private fun isDue(panel: Panel): Boolean {
        val due = due[panel.id] ?: return true
        return panel.refreshSeconds != null && clock.instant() >= due
    }

    /** Loads every panel again. */
    fun reload() = current.value.panels.keys.forEach(::reload)

    /** Loads one panel again. The old data stays until the answer arrives. */
    fun reload(panelId: String) {
        if (isClosed) return
        val inputs = current.value.inputs
        val before = current.value.panels[panelId] ?: return
        val refreshSeconds = dashboard.panels.first { it.id == panelId }.refreshSeconds ?: 0
        due[panelId] = clock.instant().plusSeconds(refreshSeconds.toLong())
        if (before.loading) return
        // The failures were about the requests before.
        val panel = before.copy(failure = null, layers = before.layers.mapValues { it.value.copy(failure = null) })
        update(panelId, panel.copy(loading = true))
        requests[panelId] =
            scope.launch {
                val answer = attempt { api.panel(dashboard, panelId, inputs) }
                // The answer can arrive although the request was cancelled.
                ensureActive()
                answer.fold(
                    onSuccess = { loadLayers(panelId, it, panel.layers, inputs) },
                    onFailure = { update(panelId, panel.copy(failure = it as ApiException)) },
                )
                finished(panelId)
            }
    }

    /** Asks for all layers of a map at once. A layer keeps the rows it has until its answer is here. */
    private suspend fun loadLayers(
        panelId: String,
        result: PanelResult,
        before: Map<String, LayerState>,
        inputs: PanelInputs,
    ) {
        val drawable = (result.data as? MapData)?.drawable.orEmpty()
        val layers = drawable.associate { layer ->
            layer.id to (before[layer.id]?.takeIf { it.drawn.layer == layer } ?: LayerState(layer))
        }
        update(panelId, PanelState(result, loading = layers.isNotEmpty(), layers = layers))
        coroutineScope {
            for (definition in drawable) {
                launch {
                    val id = definition.id
                    val layer = layers.getValue(id)
                    val answer = attempt { api.layer(dashboard, panelId, id, inputs) }
                    ensureActive()
                    val next =
                        answer.fold(
                            onSuccess = { layer.after(definition, it, result.generatedAt) },
                            onFailure = { layer.copy(failure = it as ApiException) },
                        )
                    val panel = current.value.panels.getValue(panelId)
                    update(panelId, panel.copy(layers = panel.layers + (id to next)))
                }
            }
        }
    }

    private fun finished(panelId: String) {
        val panel = current.value.panels.getValue(panelId).copy(loading = false)
        update(panelId, panel)
        panel.pause?.let { due[panelId] = maxOf(due.getValue(panelId), clock.instant().plusSeconds(it)) }
        if (panel.isGone) onPanelGone()
    }

    /** Data for the inputs before would be misleading, so it goes at once. */
    private fun change(inputs: PanelInputs) {
        if (isClosed || inputs == current.value.inputs) return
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
