package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Areas
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.WebPath

/** What the Home tab starts with. */
sealed interface Home {
    /** The dashboard the user chose as home. */
    data class Dashboard(val id: String, val title: String) : Home

    /** The same for a package. The [link] opens it when the app cannot show it. */
    data class Package(val id: String, val link: Link) : Home

    /** The favorites, below a link to the user's home dashboard when that runs only in the browser. */
    data class Favorites(val link: Link? = null) : Home

    /** [availability] is null when the user may not see dashboards. */
    data class NoDashboards(val availability: Availability?) : Home

    data class Link(val title: String, private val path: String) {
        val page: WebPath?
            get() = WebPath.parse(path)
    }

    companion object {
        fun of(bootstrap: Bootstrap): Home {
            val availability = Areas(bootstrap)[Tab.DASHBOARDS]
            if (availability != Availability.AVAILABLE) return NoDashboards(availability)
            val chosen = bootstrap.homeDashboard ?: return Favorites()
            val title = chosen.string("title").orEmpty()
            val id = chosen.string("id") ?: return Favorites()
            return when (chosen.string("type")) {
                "authored" -> Dashboard(id, title)
                "package" -> chosen.string("path")?.let { Package(id, Link(title, it)) }
                else -> null
            } ?: Favorites()
        }
    }
}
