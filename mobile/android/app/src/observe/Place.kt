package com.serviceradar.mobile.observe

import com.serviceradar.mobile.appmodel.Areas
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.WebPath

/** Where a page is shown, and what it can do there. */
class Place(
    val tab: Tab,
    val screens: Screens,
    val areas: Areas,
    /** The name of the installation. */
    val installation: String,
    /** Tells the user why a request failed. */
    val describe: (ApiException) -> String,
    val openPage: (WebPath) -> Unit,
) {
    /** Opens a page in the place of all that came after [list], which can stand next to it. */
    fun openAfter(list: Screen, open: () -> Unit) {
        screens.backTo(tab, list)
        open()
    }
}
