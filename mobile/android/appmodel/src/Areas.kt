package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.dashboards.view.MapLink
import kotlinx.serialization.json.JsonPrimitive

/** [feature] is what the tab starts with. */
enum class Tab(val feature: Feature) {
    HOME(Feature.HOME_DASHBOARD),
    DASHBOARDS(Feature.DASHBOARD_CATALOG),
}

/** Whether the installation provides something that the user is allowed to use. */
enum class Availability {
    AVAILABLE,
    STARROCKS_REQUIRED,

    /** Unavailable for a reason this app does not know. */
    UNAVAILABLE,
}

/** What the signed-in user can open. Null means that the user may not use it and does not see it. */
class Areas(bootstrap: Bootstrap) {
    private val features = bootstrap.features.associateBy { it.id }

    val tabs: List<Tab> = Tab.entries.filter { this[it] != null }

    operator fun get(tab: Tab): Availability? = when (tab) {
        Tab.HOME -> Availability.AVAILABLE
        Tab.DASHBOARDS -> availability("dashboards")
    }

    /** The app has no screen for a device or an alert. */
    fun canOpen(link: MapLink): Boolean = link is MapLink.OfDashboard

    private fun availability(id: String): Availability? {
        val feature = features[id]
        return when {
            feature?.available == true -> Availability.AVAILABLE
            feature?.reason == "permission_required" -> null
            feature?.reason == "starrocks_required" -> Availability.STARROCKS_REQUIRED
            else -> Availability.UNAVAILABLE
        }
    }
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
