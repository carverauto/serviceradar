package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Bootstrap
import org.junit.Assert.assertEquals
import org.junit.Test

class AreasTest {
    private fun bootstrap(features: Map<String, String?>, user: String = "{}"): Bootstrap {
        val entries = features.map { (id, reason) ->
            """{"id":"$id","available":${reason == null},"reason":${reason?.let { "\"$it\"" }}}"""
        }
        val document = """{"api_level":1,"user":$user,"permissions":[],"features":$entries,"home_dashboard":null}"""
        return Bootstrap.decode(document.toByteArray())
    }

    /** Everything is available except [reasons]. */
    private fun areas(vararg reasons: Pair<String, String>): Areas {
        val all = listOf("dashboards", "devices", "observability", "flows", "cameras").associateWith { null }
        return Areas(bootstrap(all + reasons))
    }

    @Test
    fun aTabWithoutPermissionIsAbsent() {
        assertEquals(Tab.entries, areas().tabs)
        val tabs = areas("devices" to "permission_required", "cameras" to "permission_required").tabs
        assertEquals(listOf(Tab.HOME, Tab.DASHBOARDS, Tab.OBSERVE), tabs)
    }

    @Test
    fun aTabThatTheInstallationLacksSaysWhy() {
        val areas = areas("dashboards" to "starrocks_required", "cameras" to "reason_of_next_year")
        assertEquals(Tab.entries, areas.tabs)
        assertEquals(Availability.STARROCKS_REQUIRED, areas[Tab.DASHBOARDS])
        assertEquals(Availability.UNAVAILABLE, areas[Tab.CAMERAS])
        assertEquals(Availability.AVAILABLE, areas[Tab.DEVICES])
    }

    @Test
    fun observeIsThereForEitherOfItsParts() {
        val flowsMissing = areas("flows" to "starrocks_required")
        assertEquals(Availability.AVAILABLE, flowsMissing[Tab.OBSERVE])
        assertEquals(Availability.STARROCKS_REQUIRED, flowsMissing.flows)

        val onlyFlows = areas("observability" to "permission_required", "flows" to "starrocks_required")
        assertEquals(Availability.AVAILABLE, onlyFlows[Tab.OBSERVE])
        assertEquals(null, onlyFlows.observability)

        val neither = areas("observability" to "permission_required", "flows" to "permission_required")
        assertEquals(null, neither[Tab.OBSERVE])
    }

    @Test
    fun aFeatureTheServerDoesNotMentionIsNotOffered() {
        assertEquals(Availability.UNAVAILABLE, Areas(bootstrap(emptyMap()))[Tab.DEVICES])
    }

    @Test
    fun aUserWithoutANameIsShownByEmail() {
        fun account(user: String) = Account.of(bootstrap(emptyMap(), user))
        val email = "operator@example.com"
        assertEquals(
            Account("Example Operator", email),
            account("""{"display_name":"Example Operator","email":"$email"}"""),
        )
        assertEquals(Account(email, email), account("""{"display_name":null,"email":"$email"}"""))
    }
}
