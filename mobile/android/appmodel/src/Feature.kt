package com.serviceradar.mobile.appmodel

/** What a user can do with the app. Each [id] is an entry in `mobile/features.json`. */
enum class Feature(val id: String) {
    MANAGE_INSTALLATIONS("installations.manage"),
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
    DASHBOARD_MAP("dashboards.map"),
    APP_LOCK("app.lock"),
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
    ;

    companion object {
        /** Unfinished features. A store build does not offer them. */
        val unreleased: Set<Feature> = setOf(
            APP_LOCK,
            DEVICE_LIST,
            DEVICE_DETAIL,
            LOGS,
            EVENTS,
            TRACES,
            METRICS,
            FLOWS,
            QUERY_EDITOR,
            SAVED_QUERIES,
            ALERT_LIST,
            ALERT_ACTIONS,
        )
    }
}
