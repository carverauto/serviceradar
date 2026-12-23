package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.explore.Mark
import com.serviceradar.mobile.explore.RowsView

// The iOS app says the same.

/** "1 of 2 cameras is not online". Null without a camera. */
internal fun camerasTitle(view: RowsView): String? {
    val rows = view.rows.map { it.row }
    if (rows.isEmpty()) return null
    val missing = rows.filter { it.status != Severity.OK }
    val state = if (missing.all { it.value == Mark.OFFLINE.word }) "offline" else "not online"
    // Of a long list the app has only the first page.
    val all = if (view.hasMore) "the first ${rows.size} cameras" else counted(rows.size, "camera")
    return when {
        rows.size == 1 -> "The camera is ${if (missing.isEmpty()) "online" else state}"
        missing.isNotEmpty() -> "${missing.size} of $all ${isOrAre(missing.size)} $state"
        else -> "${if (view.hasMore) "The first ${rows.size} cameras" else "All $all"} are online"
    }
}
