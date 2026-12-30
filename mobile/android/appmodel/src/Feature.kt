package com.serviceradar.mobile.appmodel

/** What a user can do with the app. Each [id] is an entry in `mobile/features.json`. */
enum class Feature(val id: String) {
    MANAGE_INSTALLATIONS("installations.manage"),
    SCAN_INSTALLATION("installations.scan"),
    BROWSER_SIGN_IN("signin.browser"),
    SESSION_END("session.end"),
    HOME_DASHBOARD("home.dashboard"),
    DASHBOARD_CATALOG("dashboards.catalog"),
    DASHBOARD_SEARCH("dashboards.search"),
    DASHBOARD_FAVORITE("dashboards.favorite"),
    DASHBOARD_VIEW("dashboards.view"),
    DASHBOARD_PANELS("dashboards.panels"),
    DASHBOARD_VARIABLES("dashboards.variables"),
    PACKAGE_DASHBOARD_LINK("dashboards.package_link"),
    COPY_DASHBOARD_LINK("dashboards.copy_link"),
    DASHBOARD_MAP("dashboards.map"),
    APP_LOCK("app.lock"),
    ;

    companion object {
        /** Unfinished features. A store build does not offer them. */
        val unreleased: Set<Feature> = setOf(SCAN_INSTALLATION, COPY_DASHBOARD_LINK)
    }
}
