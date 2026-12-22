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
        phone.see("Network map")
        phone.screenshot("dashboards")
        phone.tap("SITE01")
        phone.see("Closet A")
        phone.screenshot("folder")
        phone.goBack()

        phone.tap("Search")
        phone.write("site")
        phone.see("SITE01 overview")
        phone.screenshot("search")
        phone.tap("Back")

        // A new session loads every list anew.
        phone.openAccountMenu("Sign out")
        StubServer.fail(StubServer.DASHBOARDS, retryAfter = 120, always = true)
        phone.signIn()
        phone.openTab("Dashboards")
        phone.seePart("localhost:8443 cannot answer right now.")
        phone.screenshot("dashboards-failed")

        phone.openTab("Observe")
        phone.seePart("Flows need StarRocks")
        phone.screenshot("observe")
    }

    private companion object {
        const val MAX_PAGES = 30
    }
}
