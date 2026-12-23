package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.dashboards.view.MapLink
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AreasTest {
    private fun bootstrap(
        features: Map<String, String?>,
        user: String = "{}",
        permissions: List<String> = emptyList(),
    ): Bootstrap {
        val entries = features.map { (id, reason) ->
            """{"id":"$id","available":${reason == null},"reason":${reason?.let { "\"$it\"" }}}"""
        }
        val granted = permissions.map { "\"$it\"" }
        val document =
            """{"api_level":1,"user":$user,"permissions":$granted,"features":$entries,"home_dashboard":null}"""
        return Bootstrap.decode(document.toByteArray())
    }

    /** Everything is available except [reasons]. */
    private fun areas(vararg reasons: Pair<String, String>): Areas {
        val all = listOf("dashboards", "devices", "flows", "cameras").associateWith { null }
        return Areas(bootstrap(all + reasons, permissions = permissions))
    }

    private var permissions = emptyList<String>()

    @Test
    fun aTabWithoutPermissionIsAbsent() {
        permissions = listOf("observability.alerts.view")
        assertEquals(Tab.entries, areas().tabs)
        permissions = emptyList()
        val none = "permission_required"
        assertEquals(listOf(Tab.HOME, Tab.EXPLORE), areas("devices" to none, "cameras" to none).tabs)
        val nothing = areas("devices" to none, "cameras" to none, "flows" to none, "dashboards" to none)
        assertEquals("queries alone lead to nothing the user may see", listOf(Tab.HOME), nothing.tabs)
    }

    @Test
    fun aTabThatTheInstallationLacksSaysWhy() {
        val areas = areas("dashboards" to "starrocks_required", "cameras" to "reason_of_next_year")
        assertNull("nothing that the user could wait for", areas.dashboards)
        assertEquals(Availability.UNAVAILABLE, areas[Tab.CAMERAS])
        assertEquals(Availability.AVAILABLE, areas[Tab.DEVICES])
    }

    @Test
    fun theMenuHasOnlyWhatTheUserMayRead() {
        val noFlows = "flows" to "permission_required"
        permissions = listOf("observability.logs.view", "observability.alerts.manage")
        assertEquals(listOf("Logs", "SRQL query", "Saved queries"), areas(noFlows).observe.map { it.title })
    }

    @Test
    fun aMapLinksOnlyToWhatTheUserMayRead() {
        val device = MapLink.Device("sr:1")
        val alert = MapLink.Alert("a-1")
        assertEquals(listOf(true, false), listOf(device, alert).map(areas()::canOpen))
        permissions = listOf("observability.alerts.view")
        val areas = areas("devices" to "permission_required")
        assertEquals(listOf(false, true), listOf(device, alert).map(areas::canOpen))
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
