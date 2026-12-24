package com.serviceradar.mobile.uitests

import org.junit.Test

/** Pictures of Home, Alerts and an alert in every state of an installation, for people to look at. */
class StateLooksTest {
    @Test
    fun light() = tour(Look.LIGHT)

    @Test
    fun dark() = tour(Look.DARK)

    @Test
    fun largestText() = tour(Look.LARGEST_TEXT)

    @Test
    fun wideTablet() = tour(Look.WIDE_TABLET)

    private fun tour(look: Look) {
        val phone = Phone(look).reset()
        StubServer.tell("outage")
        phone.signInFromStart()
        phone.see("12 devices are offline at Porto")
        phone.screenshot("home-critical")
        phone.scrollTo("All alerts")
        phone.screenshot("home-critical-hours")
        phone.openTab("Explore")
        phone.see("core-sw-01 is offline")
        phone.screenshot("explore-red-bar")
        alerts(phone)
        devices(phone)

        // The outage begins anew, and its alert is acknowledged.
        phone.openTab("Home")
        StubServer.tell("outage")
        phone.pullUntil("Acknowledge")
        phone.tap("Acknowledge")
        phone.seePart("You acknowledged it at ")
        phone.screenshot("home-acknowledged")
        for ((story, title) in STORIES) {
            StubServer.tell(story)
            phone.pullUntil(title)
            phone.screenshot("home-${story.replace('_', '-')}")
        }
        phone.openTab("Alerts")
        phone.pullUntil("No open alerts")
        phone.screenshot("alerts-none")

        StubServer.fail(StubServer.queriesOf("alerts"), always = true)
        phone.openTab("Home")
        phone.pullUntil("the last state") { "No answer since " in it.label }
        phone.screenshot("home-old")
    }

    /** Starts at an outage with one alert that nobody has. */
    private fun alerts(phone: Phone) {
        phone.openTab("Alerts")
        phone.see("Open")
        phone.screenshot("alerts")
        phone.tap("Open")
        phone.see("More")
        phone.scrollTo("Offline at Porto")
        phone.screenshot("alert")
        phone.scrollTo("Alert raised")
        phone.screenshot("alert-below")

        phone.tap("Snooze")
        phone.see("15 minutes")
        phone.screenshot("alert-snooze")
        phone.tap("Cancel")
        phone.seeNoLonger("15 minutes")
        phone.tap("More")
        phone.tap("Resolve")
        phone.see("Keep it open")
        phone.screenshot("alert-resolve")
        phone.tap("Keep it open")
        phone.seeNoLonger("Keep it open")
        phone.backToList()

        phone.scrollAndTap("db-02 disk is 88% full")
        phone.see("Resolve")
        phone.scrollTo("above the limit of 85% since ")
        phone.screenshot("alert-limit")
        phone.backToList()

        StubServer.tell("very_many")
        phone.pullUntil("more alerts than the app has") { it.label.startsWith("Open ") && it.label.endsWith("+") }
        phone.screenshot("alerts-very-many")
    }

    /** The same outage, with ports that have faults. */
    private fun devices(phone: Phone) {
        StubServer.tell("devices")
        phone.openTab("Devices")
        phone.pullUntil("12 of 31 offline")
        phone.screenshot("devices-outage")
        phone.scrollAndTap("Offline 12")
        // The largest text puts a list below the screen.
        phone.scrollTo("core-sw-01")
        phone.screenshot("devices-offline")
        phone.scrollAndTap("core-sw-01")
        phone.seePart("Offline for ")
        phone.scrollTo("Last reply at ")
        phone.screenshot("device-offline")
        phone.scrollTo("Power supply 2 has no input")
        phone.screenshot("device-offline-below")
        phone.backToList()
        phone.pullUntil("Porto")
        phone.tap("Porto")
        phone.tap("All 31")
        phone.tap("Search")
        // The field must not have the same text as the row.
        phone.write("sw-02")
        phone.scrollAndTap("core-sw-02")
        phone.scrollTo("2 ports are down, 2 have errors")
        phone.screenshot("device-ports-with-faults")
        phone.scrollAndTap("All 50 ports")
        phone.see("Up 36")
        phone.screenshot("ports")
        phone.tap("Down 14")
        phone.see("Down")
        phone.scrollTo("Link to wan-1")
        phone.screenshot("ports-down")
        phone.goBack()
        phone.see("All 50 ports")
        phone.backToList()
    }

    private companion object {
        /** The last one has no open alerts. */
        val STORIES =
            listOf(
                "fault" to "ap-12 is offline at Hamburg",
                "warnings" to "No device is offline, 2 warnings are open",
                "three_sites" to "71 devices are offline at 3 sites",
                "very_many" to "312 devices are offline at Lisbon",
                "no_sites" to "12 devices are offline",
                "empty" to "No devices yet",
                "one_site" to "All 64 devices are online",
                "calm" to "All 214 devices are online",
            )
    }
}
