package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.view.MapLink
import org.junit.Assert.assertEquals
import org.junit.Test

class AreasTest {
    private fun bootstrap(features: Map<String, String?>, user: String = "{}"): Bootstrap {
        val entries = features.map { (id, reason) ->
            """{"id":"$id","available":${reason == null},"reason":${reason?.let { "\"$it\"" }}}"""
        }
        val document =
            """{"api_level":1,"user":$user,"permissions":[],"features":$entries,"home_dashboard":null}"""
        return Bootstrap.decode(document.toByteArray())
    }

    private fun areas(reason: String?) = Areas(bootstrap(mapOf("dashboards" to reason)))

    @Test
    fun aTabWithoutPermissionIsAbsent() {
        assertEquals(Tab.entries, areas(null).tabs)
        assertEquals(listOf(Tab.HOME), areas("permission_required").tabs)
    }

    @Test
    fun aTabThatTheInstallationLacksSaysWhy() {
        assertEquals(Tab.entries, areas("starrocks_required").tabs)
        assertEquals(Availability.STARROCKS_REQUIRED, areas("starrocks_required")[Tab.DASHBOARDS])
        assertEquals(Availability.UNAVAILABLE, areas("reason_of_next_year")[Tab.DASHBOARDS])
        assertEquals(Availability.AVAILABLE, areas(null)[Tab.DASHBOARDS])
    }

    @Test
    fun aMapLinksOnlyToWhatTheAppCanShow() {
        val links =
            listOf(MapLink.OfDashboard(DashboardType.AUTHORED, "d-1"), MapLink.Device("sr:1"), MapLink.Alert("a-1"))
        assertEquals(listOf(true, false, false), links.map(areas(null)::canOpen))
    }

    @Test
    fun aFeatureTheServerDoesNotMentionIsNotOffered() {
        assertEquals(Availability.UNAVAILABLE, Areas(bootstrap(emptyMap()))[Tab.DASHBOARDS])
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
