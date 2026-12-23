package com.serviceradar.mobile.appmodel

/** What a user can do with the app. Each [id] is an entry in `mobile/features.json`. */
enum class Feature(val id: String) {
    MANAGE_INSTALLATIONS("installations.manage"),
    BROWSER_SIGN_IN("signin.browser"),
    SESSION_END("session.end"),
    HOME_DASHBOARD("home.dashboard"),
    HOME_STATE("home.state"),
    HOME_LAST_HOURS("home.last_hours"),
    DASHBOARD_CATALOG("dashboards.catalog"),
    DASHBOARD_SEARCH("dashboards.search"),
    DASHBOARD_FAVORITE("dashboards.favorite"),
    DASHBOARD_VIEW("dashboards.view"),
    DASHBOARD_PANELS("dashboards.panels"),
    DASHBOARD_VARIABLES("dashboards.variables"),
    PACKAGE_DASHBOARD_LINK("dashboards.package_link"),
    DASHBOARD_MAP("dashboards.map"),
    APP_LOCK("app.lock"),
    ABOUT("app.about"),
    DEVICE_LIST("devices.list"),
    DEVICE_DETAIL("devices.detail"),
    LOGS("observe.logs"),
    EVENTS("observe.events"),
    TRACES("observe.traces"),
    METRICS("observe.metrics"),
    FLOWS("observe.flows"),
    QUERY_EDITOR("observe.query"),
    SAVED_QUERIES("observe.saved_queries"),
    ALERT_LIST("alerts.list"),
    ALERT_ACTIONS("alerts.actions"),
    ALERT_OVERVIEW("alerts.overview"),
    ALERT_TIMELINE("alerts.timeline"),
    CAMERA_LIST("cameras.browse"),
    CAMERA_LIVE("cameras.live"),
    CAMERA_RECORDINGS("cameras.recordings"),
    ;

    companion object {
        /** Unfinished features. A store build does not offer them. */
        val unreleased: Set<Feature> = setOf(
            ABOUT,
            HOME_STATE,
            HOME_LAST_HOURS,
            ALERT_OVERVIEW,
            ALERT_TIMELINE,
            CAMERA_LIST,
            CAMERA_LIVE,
            CAMERA_RECORDINGS,
        )
    }
}
