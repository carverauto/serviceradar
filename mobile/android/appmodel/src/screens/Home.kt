package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.PagedList

/** The dashboard the user chose as home. The app may learn only later that it cannot show a package. */
data class HomeDashboard(val type: DashboardType, val id: String, val title: String) {
    companion object {
        /** Null when the user chose none, or one that the app does not know. */
        fun of(bootstrap: Bootstrap): HomeDashboard? {
            val chosen = bootstrap.homeDashboard ?: return null
            val type =
                when (chosen.string("type")) {
                    "authored" -> DashboardType.AUTHORED
                    "package" -> DashboardType.PACKAGE
                    else -> return null
                }
            val title = chosen.string("title")?.ifBlank { null } ?: "Home dashboard"
            return HomeDashboard(type, chosen.string("id") ?: return null, title)
        }
    }
}

/** The state of the installation and the last hours. */
class HomeScreen internal constructor(
    /** In place of a state that the user may not see. */
    val cameras: CameraListScreen?,
) : Screen(Feature.HOME_STATE) {
    override suspend fun whileShown() = cameras?.whileShown() ?: Unit

    override fun close() {
        cameras?.close()
    }
}

/** The start of the tab Explore: the dashboards, the lists and the queries. */
class ExploreScreen internal constructor(
    /** Null when the user chose none. */
    val homeDashboard: HomeDashboard?,
    /** The root of all folders, which has the favorites. Null when the user may not see dashboards. */
    private val root: FolderScreen?,
) : Screen(Feature.HOME_DASHBOARD) {
    val favorites: PagedList<Int, FolderPage>? = root?.list

    override suspend fun whileShown() = root?.whileShown() ?: Unit

    override fun favoriteChanged(type: DashboardType, id: String, isFavorite: Boolean) {
        root?.favoriteChanged(type, id, isFavorite)
    }

    override fun close() {
        root?.close()
    }
}
