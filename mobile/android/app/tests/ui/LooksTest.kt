package com.serviceradar.mobile.uitests

import org.junit.Test

/** Pictures of the screens for people to look at, but for those of [StateLooksTest]. That each screen works is up to the other tests. */
class LooksTest {
    @Test
    fun light() = tour(Look.LIGHT)

    @Test
    fun dark() = tour(Look.DARK)

    @Test
    fun largestText() = tour(Look.LARGEST_TEXT)

    @Test
    fun tablet() = tour(Look.TABLET)

    private fun tour(look: Look) {
        val phone = Phone(look).reset()
        phone.see("Connect")
        phone.screenshot("connect")
        phone.connect(StubServer.DEAD_ADDRESS)
        phone.seePart("localhost:9 cannot be reached.")
        phone.screenshot("connect-refused")

        phone.connect(StubServer.ADDRESS)
        phone.see("Sign in to localhost:8443")
        phone.screenshot("sign-in")
        phone.signIn { phone.screenshot("browser") }

        phone.seeTabs()
        phone.openTab("Explore")
        phone.see("SITE01 overview")
        phone.screenshot("explore")
        phone.openHomeDashboard()
        phone.see("42")
        phone.screenshot("dashboard-1")
        var page = 2
        while (phone.find("Flows need StarRocks on this installation") == null) {
            check(page < MAX_PAGES) { "the end of the dashboard was not reached" }
            phone.swipe(from = 0.7, to = 0.2)
            phone.screenshot("dashboard-$page")
            page++
        }
        phone.goBack()

        phone.openDashboards()
        phone.see("Favorites")
        phone.screenshot("dashboards")
        phone.tap("SITE01")
        phone.see("Closet A")
        phone.screenshot("folder")
        phone.goBack()
        phone.see("Favorites")
        maps(phone)

        phone.tap("Search")
        phone.write("site")
        phone.see("SITE01 overview")
        phone.screenshot("search")
        phone.tap("Back")
        phone.goBack()
        devices(phone)
        lists(phone)
        editor(phone)
        cameras(phone)
        phone.openTab("Home")
        phone.openAccountMenu("Switch installation")
        phone.scrollTo("App lock")
        phone.screenshot("app-lock")
        phone.tap("Back")
        phone.openAccountMenu("About ServiceRadar")
        phone.seePart("Version ")
        phone.screenshot("about")
        phone.tap("Back")

        // A new session loads every list anew.
        phone.openAccountMenu("Sign out")
        StubServer.fail(StubServer.DASHBOARDS, retryAfter = 120, always = true)
        phone.signIn()
        phone.openTab("Explore")
        phone.seePart("localhost:8443 cannot answer right now.")
        phone.screenshot("dashboards-failed")
    }

    /** Starts and ends in the catalog. */
    private fun maps(phone: Phone) {
        phone.tapMiddle(phone.openMap("Site map", MapColor.CRITICAL))
        phone.see("down")
        phone.screenshot("map-row")
        phone.goBack()
        phone.see("Open full dashboard")
        phone.screenshot("map")
        phone.scrollTo("Show as list")
        phone.screenshot("map-below")
        phone.tap("Show as list")
        phone.see("Sites (8)")
        phone.screenshot("map-list")
        phone.swipe(from = 0.7, to = 0.2)
        phone.screenshot("map-list-below")
        phone.goBack()
        phone.see("Show as list")
        phone.enlargeMap(checkNotNull(phone.findMap()))
        phone.screenshot("map-closer")
        phone.goBack()

        phone.openMap("Terminal map", MapColor.OK)
        phone.screenshot("map-tiles")
        phone.goBack()
    }

    private fun devices(phone: Phone) {
        phone.openTab("Devices")
        phone.see("host01.example.com")
        phone.screenshot("devices")
        phone.scrollAndTap("All 45")
        phone.see("host02.example.com")
        phone.screenshot("devices-all")
        phone.scrollAndTap("host01.example.com")
        phone.seePart("Online")
        phone.screenshot("device")
        phone.scrollTo("CPU, ")
        phone.screenshot("device-measures")
        phone.goBack()
        phone.scrollAndTap("host01.example.com")
        phone.scrollAndTap("All 12 ports")
        phone.see("Up 10")
        phone.screenshot("device-ports")
        phone.scrollAndTap("eth01")
        phone.scrollTo("In, ")
        phone.screenshot("interface")
        phone.goBack()
        phone.see("Uplink to SITE02")
        phone.goBack()
        phone.see("All 12 ports")
        phone.goBack()
    }

    private fun lists(phone: Phone) {
        phone.openTab("Explore")
        phone.scrollTo("SRQL query")
        phone.screenshot("explore-data")
        phone.scrollAndTap("Logs")
        phone.scrollTo("Request 1 failed: connection refused")
        phone.screenshot("logs")
        phone.scrollAndTap("Request 1 failed: connection refused")
        phone.seePart("while calling 192.0.2.20:8443")
        phone.screenshot("log")
        phone.scrollAndTap("Open trace")
        phone.scrollTo("SELECT stock")
        phone.screenshot("trace")
        phone.goBack()
        phone.see("Log")
        phone.goBack()
        phone.see("Request 1 failed: connection refused")
        phone.goBack()

        for ((list, first) in FIRST_ROWS) {
            phone.scrollAndTap(list)
            phone.scrollTo(first)
            phone.screenshot(list.lowercase())
            phone.goBack()
        }
    }

    /** Starts at the end of Explore. */
    private fun editor(phone: Phone) {
        phone.scrollAndTap("SRQL query")
        phone.see("Run")
        phone.write("in:logs sev")
        phone.see("severity:")
        phone.screenshot("query-editor")
        phone.write("in:nothing")
        phone.tap("Run")
        phone.see("Edit query")
        phone.screenshot("query-refused")
        phone.tap("Edit query")
        phone.see("Run")
        phone.write("in:logs stats:\"count() as total by severity\"")
        phone.tap("Run")
        phone.scrollTo("total: 30")
        phone.screenshot("query-result")
        phone.goBack()

        phone.tapAboveKeyboard("Save")
        phone.see(NAME_HINT)
        phone.screenshot("save-query")
        phone.tap("Cancel")
        phone.seeNoLonger(NAME_HINT)
        phone.saveQueryAs("Logs by severity")
        phone.seeNoLonger(NAME_HINT)
        phone.tap("Back")
        phone.scrollAndTap("Saved queries")
        phone.see("Logs by severity")
        phone.screenshot("saved-queries")
        phone.goBack()
    }

    private fun cameras(phone: Phone) {
        phone.openTab("Cameras")
        phone.scrollTo("SITE01 entrance")
        phone.seePart(" ago")
        phone.screenshot("cameras")
        phone.scrollAndTap("SITE01 entrance")
        phone.see("Connecting")
        phone.screenshot("camera")
        phone.scrollAndTap("Previous day")
        phone.scrollTo("Timeline")
        phone.setProgress("Timeline", 0.5f)
        phone.tap("Play")
        phone.see("Pause")
        phone.screenshot("recordings")
        phone.backToList()
    }

    private companion object {
        const val MAX_PAGES = 30
        val FIRST_ROWS =
            listOf(
                "Events" to "Login failed on host01.example.com",
                "Traces" to "POST /orders/1",
                "Metrics" to "POST /orders/1",
            )
    }
}
