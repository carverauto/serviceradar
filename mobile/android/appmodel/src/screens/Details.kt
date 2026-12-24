package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.dashboards.view.RowView
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * The row that the user has open over a screen. It stays as it was when new rows arrive. The screen keeps
 * it, because nothing that is drawn outlives a locked app.
 */
class Details<T : Any> internal constructor() {
    private val current = MutableStateFlow<T?>(null)

    /** Null while no row is open. */
    val state: StateFlow<T?> = current.asStateFlow()

    fun open(row: T) {
        current.value = row
    }

    fun close() {
        current.value = null
    }
}

/** A row of a panel. Only one of a map has a [link], which the user may not be allowed to open. */
data class PanelRow(val panelId: String, val row: RowView, val link: MapLink? = null)
