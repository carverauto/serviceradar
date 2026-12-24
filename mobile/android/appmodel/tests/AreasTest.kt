package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.DeviceSection
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.dashboards.view.MapLink
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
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
    fun observeIsThereWhenThereIsSomethingToRead() {
        val noFlows = "flows" to "permission_required"
        permissions = listOf("observability.logs.view", "observability.alerts.manage")
        assertEquals(listOf("Logs", "SRQL query", "Saved queries"), areas(noFlows).observe.map { it.title })
        // Queries alone would lead to nothing the user may see.
        permissions = emptyList()
        assertEquals(null, areas(noFlows)[Tab.OBSERVE])
        assertEquals(Availability.AVAILABLE, areas("flows" to "starrocks_required")[Tab.OBSERVE])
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

    /** The server refuses the cameras of a device to a user who may only see recordings. */
    @Test
    fun aDeviceShowsCamerasOnlyToWhoMaySeeThem() {
        fun sections(reason: String) = DeviceSection.of(areas("camera_live_view" to reason))
        assertFalse(DeviceSection.CAMERAS in sections("permission_required"))
        assertTrue("the installation is the reason", DeviceSection.CAMERAS in sections("webrtc_disabled"))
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
