package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.cameras.CameraAccess
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.state.StateAccess
import kotlinx.serialization.json.JsonPrimitive

/** [feature] is what the tab starts with. */
enum class Tab(val feature: Feature) {
    HOME(Feature.HOME_STATE),
    ALERTS(Feature.ALERT_OVERVIEW),
    DEVICES(Feature.DEVICE_LIST),
    CAMERAS(Feature.CAMERA_LIST),
    EXPLORE(Feature.QUERY_EDITOR),
}

/** Whether the installation provides something that the user is allowed to use. */
enum class Availability {
    AVAILABLE,

    /** Unavailable for a reason this app does not know. */
    UNAVAILABLE,
}

/** What the signed-in user can open. Null means that nobody offers it to them, so that they do not see it. */
class Areas(bootstrap: Bootstrap) {
    private val features = bootstrap.features.associateBy { it.id }

    private val permissions = bootstrap.permissions

    /** The dashboards of the tab Explore. */
    val dashboards: Availability? = availability("dashboards")

    /** The menu of the tab Explore, without what the user cannot see. */
    val observe: List<ObserveItem> =
        OBSERVE_LISTS.mapNotNull { list -> this[list]?.let { ObserveItem.OfList(list, it) } } +
            listOf(ObserveItem.Query, ObserveItem.SavedQueries)

    /** What Home and Alerts may ask for and show. */
    val state = StateAccess(
        hasDevices = canOpen(ExploreList.DEVICES),
        hasAlerts = canOpen(ExploreList.ALERTS),
        canChangeAlerts = "observability.alerts.manage" in permissions,
        email = Account.of(bootstrap).email,
    )

    /** Whether a camera opens, also one of a device. */
    val canOpenCameras: Boolean = this[Tab.CAMERAS] == Availability.AVAILABLE

    val cameras = CameraAccess(cameraLive(), hasRecordings = "devices.cameras.recordings.view" in permissions)

    val canChangeAlerts: Boolean = state.canChangeAlerts

    val tabs: List<Tab> = Tab.entries.filter { this[it] != null }

    operator fun get(tab: Tab): Availability? = when (tab) {
        Tab.HOME -> Availability.AVAILABLE

        Tab.ALERTS -> this[ExploreList.ALERTS]

        Tab.DEVICES -> availability("devices")

        Tab.CAMERAS -> availability("cameras")

        // The tab explains each of its parts itself.
        Tab.EXPLORE -> Availability.AVAILABLE.takeIf {
            dashboards != null || observe.any { it is ObserveItem.OfList }
        }
    }

    operator fun get(list: ExploreList): Availability? = when (list) {
        ExploreList.DEVICES -> availability("devices")
        ExploreList.ALERTS -> permission("alerts")
        ExploreList.LOGS -> permission("logs")
        ExploreList.EVENTS -> permission("events")
        ExploreList.TRACES -> permission("traces")
        ExploreList.METRICS -> permission("metrics")
        ExploreList.FLOWS -> availability("flows")
    }

    fun canOpen(list: ExploreList): Boolean = this[list] == Availability.AVAILABLE

    fun canOpen(link: MapLink): Boolean = when (link) {
        is MapLink.Device -> canOpen(ExploreList.DEVICES)
        is MapLink.Alert -> canOpen(ExploreList.ALERTS)
        is MapLink.OfDashboard -> true
    }

    private fun cameraLive(): CameraAccess.Live? {
        val feature = features["camera_live_view"]
        return when {
            feature == null || feature.reason == "permission_required" -> null
            feature.available -> CameraAccess.Live.ON
            else -> CameraAccess.Live.OFF
        }
    }

    private fun permission(area: String) = Availability.AVAILABLE.takeIf { "observability.$area.view" in permissions }

    private fun availability(id: String): Availability? {
        val feature = features[id]
        return when {
            feature?.available == true -> Availability.AVAILABLE

            // The installation has no store for it, which is nothing that the user can change.
            feature?.reason in setOf("permission_required", "starrocks_required") -> null

            else -> Availability.UNAVAILABLE
        }
    }

    private companion object {
        val OBSERVE_LISTS = listOf(
            ExploreList.ALERTS,
            ExploreList.LOGS,
            ExploreList.EVENTS,
            ExploreList.TRACES,
            ExploreList.METRICS,
            ExploreList.FLOWS,
        )
    }
}

sealed class ObserveItem(val title: String) {
    data class OfList(val list: ExploreList, val availability: Availability) : ObserveItem(list.title)

    data object Query : ObserveItem("SRQL query")

    data object SavedQueries : ObserveItem("Saved queries")
}

/** The signed-in user. [name] is the email address when the user has no display name. */
data class Account(val name: String, val email: String) {
    companion object {
        fun of(bootstrap: Bootstrap): Account {
            fun text(name: String) = (bootstrap.user[name] as? JsonPrimitive)?.takeIf { it.isString }?.content.orEmpty()
            val email = text("email")
            return Account(text("display_name").ifBlank { email }, email)
        }
    }
}
