package com.serviceradar.mobile.appmodel

/** What a user can do with the app. Each [id] is an entry in `mobile/features.json`. */
enum class Feature(val id: String) {
    MANAGE_INSTALLATIONS("installations.manage"),
    BROWSER_SIGN_IN("signin.browser"),
    SESSION_END("session.end"),
    APP_LOCK("app.lock"),
    ;

    companion object {
        /** Unfinished features. A store build does not offer them. */
        val unreleased: Set<Feature> = emptySet()
    }
}
