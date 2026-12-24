package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DeviceTest {
    @Test
    fun pagesFiltersAndSearchesTheDevices() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Devices")
        // The tab begins with the devices that are online.
        phone.see("host01.example.com")
        assertNull(phone.find("host02.example.com"))
        phone.tap("Search")

        // Home asks for the devices too, but only once in a minute, so this is not the request that fails.
        StubServer.fail(StubServer.queriesOf("devices"))
        phone.write("host4")
        phone.see("localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("devices-failed")
        phone.tap("Try again")
        phone.see("host40.example.com")

        // Not on the first page, so only the server can find it.
        phone.write("host21")
        phone.see("host21.example.com")
        assertNull(phone.find("host02.example.com"))
        phone.write("192.0.2.10")
        phone.see("host10.example.com")
        phone.write("nothing like this")
        phone.see("No devices match.")

        phone.write("")
        phone.see("Offline 5")
        phone.choose("Availability", "Unknown")
        phone.see("Availability: Unknown")
        phone.see("host03.example.com")
        assertNull(phone.find("host01.example.com"))
        phone.tap("End search")
        phone.seeNoLonger("Availability: Unknown")
        phone.tap("All 45")
        // One list by name, whatever their state is.
        phone.see("host02.example.com")
        phone.see("host03.example.com")
        phone.scrollTo("host45.example.com")
        assertEquals(setOf(null, "20", "40"), StubServer.pagesOf("devices").toSet())
    }

    @Test
    fun keepsTheChosenDevicesAfterOneWasOpen() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.see("Online 35")
        phone.tap("Offline 5")
        phone.tap("host02.example.com")
        phone.seePart("Offline for ")
        phone.goBack()
        phone.see("host42.example.com")
        assertNull(phone.find("host01.example.com"))

        StubServer.tell("calm")
        phone.pullUntil("Offline 0")
        phone.see("Online 214")
        phone.tap("Offline 0")
        phone.see("No device is offline.")
    }

    @Test
    fun showsADeviceAndTriesAFailedPartAgain() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.tap("All 45")
        // The other parts of the page must show nevertheless.
        StubServer.fail(StubServer.queriesOf("interfaces"))
        phone.scrollAndTap("host01.example.com")
        phone.seePart("Online for ")
        phone.scrollTo("1 outage")
        phone.scrollAndTap("All times")
        phone.see("Last 7 days")
        phone.seePart(" to now")
        phone.goBack()
        phone.scrollTo("localhost:8443 cannot answer right now.")
        phone.scrollAndTap("Try again")
        phone.scrollAndTap("Memory")
        val label = phone.scrollTo("Memory, ").label
        phone.setProgress(label, part = 0.5f)
        phone.seeNoLonger(label)
        phone.choose("24 hours", "7 days", first = "1 hour")
        phone.scrollTo("Memory, ")

        phone.scrollAndTap("SITE01 entrance")
        phone.see("Connecting")
        phone.goBack()
        phone.scrollAndTap("Logs")
        phone.see("Request 41 failed: connection refused")
        phone.seePart("Device: sr:")
        phone.goBack()
        phone.scrollAndTap("Open in browser")
        phone.see("/devices/sr:00000000-0000-4000-8000-000000000101")
        // Only that closes the browser, which lies over the page. Another start of the app leaves it there.
        phone.goBack()
        phone.scrollTo("00:00:5E:00:53:01")
    }

    @Test
    fun goesFromADeviceToTheChartOfAPort() {
        val phone = signedInDuringAnOutage()
        phone.tap("Porto")
        phone.tap("All 31")
        phone.scrollAndTap("core-sw-02")
        phone.scrollTo("34 of 48 ports are up")
        // The ports that work stand before the line about the faults.
        phone.scrollTo("2 ports are down, 2 have errors")
        val faults = phone.see("2 ports are down, 2 have errors")
        val busiest = phone.see("ge-0/0/1")
        assertTrue("the faults stand before the ports that work", busiest.bounds.bottom <= faults.bounds.top)
        phone.tap("ge-0/0/1")
        // All of its chart, without scrolling.
        val chart = phone.seePart("In, ")
        val pixels = UiTests.running.targetContext.resources.displayMetrics.density
        assertTrue("only a part of the chart is on the screen", chart.bounds.height() >= CHART_HEIGHT * pixels)
        phone.choose("24 hours", "1 hour", first = "7 days")
        phone.see("1 hour")
        phone.goBack()

        phone.scrollAndTap("2 ports are down, 2 have errors")
        phone.see("Link to wan-1")
        phone.goBack()
        phone.scrollAndTap("All 50 ports")
        phone.see("ge-0/0/2")
        assertNull(phone.find("ge-0/0/7"))
        phone.tap("Down 14")
        phone.tap("ge-0/0/7")
        phone.seeNoLonger("Down 14")
        phone.goBack()
        // The choice stays.
        phone.see("ge-0/0/12")
        phone.tap("All 50")
        phone.see("Down, Link to wan-1")
        phone.goBack()
        phone.see("All 50 ports")
    }

    @Test
    fun acknowledgesTheAlertOfADeviceOnItsPage() {
        val phone = signedInDuringAnOutage()
        phone.tap("Offline 12")
        phone.tap("core-sw-01")
        phone.seePart("Offline for ")
        phone.scrollTo("Power supply 2 has no input")
        phone.tap("Acknowledge")
        phone.seeNoLonger("Acknowledge")
        assertEquals(1, StubServer.countOf("acknowledge"))
        phone.goBack()
        phone.see("ups-02")
    }

    @Test
    fun keepsTheListNextToADeviceOnAWideTablet() {
        val phone = signedInDuringAnOutage(Look.WIDE_TABLET)
        // The first one opens by itself.
        phone.seePart("Online for ")
        phone.tap("Offline 12")
        phone.tap("ups-02")
        phone.waitUntil("its page next to its row") { phone.screen.items().count { it.label == "ups-02" } == 2 }
        phone.see("Offline 12")
    }

    private fun signedInDuringAnOutage(look: Look = Look.LIGHT): Phone {
        val phone = Phone(look).reset()
        StubServer.tell("devices")
        phone.signInFromStart()
        phone.openTab("Devices")
        phone.see("12 of 31 offline")
        return phone
    }

    private companion object {
        /** Of the drawing, without the times below it. */
        const val CHART_HEIGHT = 150
    }
}
