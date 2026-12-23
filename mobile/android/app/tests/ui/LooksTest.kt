package com.serviceradar.mobile.uitests

import org.junit.Test

/** Pictures of every screen for people to look at. That each screen works is up to the other tests. */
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

        phone.see("42")
        phone.screenshot("home-1")
        var page = 2
        while (phone.find("Flows need StarRocks on this installation") == null) {
            check(page < MAX_PAGES) { "the end of the dashboard was not reached" }
            phone.swipe(from = 0.8, to = 0.3)
            phone.screenshot("home-$page")
            page++
        }

        phone.openTab("Dashboards")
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
        phone.openAccountMenu("Switch installation")
        phone.scrollTo("App lock")
        phone.screenshot("app-lock")
        phone.tap("Back")

        // A new session loads every list anew.
        phone.openAccountMenu("Sign out")
        StubServer.fail(StubServer.DASHBOARDS, retryAfter = 120, always = true)
        phone.signIn()
        phone.openTab("Dashboards")
        phone.seePart("localhost:8443 cannot answer right now.")
        phone.screenshot("dashboards-failed")
    }

    /** Starts and ends in the catalog. */
    private fun maps(phone: Phone) {
        phone.tapMiddle(phone.openMap("Site map", MapColor.CRITICAL))
        phone.see("down")
        phone.screenshot("map-row")
        phone.closeSheet("down")
        phone.see("Open full dashboard")
        phone.screenshot("map")
        phone.scrollTo("Show as list")
        phone.screenshot("map-below")
        phone.tap("Show as list")
        phone.see("Sites (8)")
        phone.screenshot("map-list")
        phone.swipe(from = 0.8, to = 0.3)
        phone.screenshot("map-list-below")
        phone.closeSheet("Sites (8)")
        phone.see("Show as list")
        phone.enlargeMap(checkNotNull(phone.findMap()))
        phone.screenshot("map-closer")
        phone.goBack()

        phone.openMap("Terminal map", MapColor.OK)
        phone.screenshot("map-tiles")
        phone.goBack()
    }

    private companion object {
        const val MAX_PAGES = 30
    }
}
