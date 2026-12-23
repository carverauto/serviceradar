package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.dashboards.Cell
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.srqlRow
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.text
import kotlinx.serialization.json.JsonObject

/** A camera of the list, or of a device. The [row] has its name, vendor and availability, and [source] all of it. */
data class Camera(val id: String, val vendor: String?, val row: RowView, val source: SrqlRow) {
    val name: String
        get() = row.title

    companion object {
        /** Returns null for a row that says of no camera which one it is. */
        fun of(row: SrqlRow): Camera? {
            val fields = fields(row)
            val id = fields.text("id")?.takeIf(WebPath::isId) ?: return null
            return Camera(id, fields.text("vendor"), DeviceView.camera(fields).row, fields)
        }

        /** The row of the list. Its key is the ID of the camera. */
        fun listed(row: SrqlRow) = ExploreRow(of(row)?.id, row) { DeviceView.camera(fields(row)).row }

        /** Some answers have one column, which holds the camera. */
        private fun fields(row: SrqlRow): SrqlRow =
            ((row["payload"] as? Cell.Nested)?.value as? JsonObject)?.let(::srqlRow) ?: row
    }
}

/** What the user may do with cameras. [live] is null when they may not watch them, and then see no stills either. */
data class CameraAccess(val live: Live?, val hasRecordings: Boolean) {
    enum class Live {
        ON,

        /** Turned off on this installation. */
        OFF,
    }
}
