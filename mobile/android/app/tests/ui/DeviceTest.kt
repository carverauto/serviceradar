package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DeviceTest {
    @Test
    fun pagesFiltersAndSearchesTheDevices() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Devices")
        // Those that are offline come first.
        phone.see("host02.example.com")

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
        phone.see("host03.example.com")
        phone.choose("Availability", "Offline")
        phone.see("Availability: Offline")
        phone.see("host42.example.com")
        assertNull(phone.find("host03.example.com"))
        phone.choose("Availability: Offline", "Any")
        phone.see("host03.example.com")
        phone.scrollTo("host45.example.com")
        assertEquals(setOf(null, "20", "40"), StubServer.pagesOf("devices").toSet())
    }

    @Test
    fun showsADeviceAndTriesAFailedSectionAgain() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Devices")
        // The other parts of the page must show nevertheless.
        StubServer.fail(StubServer.queriesOf("interfaces"))
        phone.scrollAndTap("host01.example.com")
        phone.seePart("Online for ")
        phone.scrollTo("Offline to Online")
        phone.scrollTo("CPU usage is high on host01.example.com")
        phone.scrollTo("Line chart from ")
        phone.scrollTo("Disk (average)")
        phone.scrollTo("localhost:8443 cannot answer right now.")
        phone.scrollAndTap("Try again")
        phone.scrollTo("Uplink to SITE02")

        phone.scrollAndTap("All interfaces")
        phone.scrollAndTap("eth12")
        phone.see("Ethernet 12")
        phone.scrollTo("Line chart from ")
        phone.choose("Time: Last 24 hours", "Last hour", first = "Last 7 days")
        phone.see("Time: Last hour")
        phone.scrollTo("Line chart from ")
        phone.goBack()
        phone.see("eth12")
        phone.goBack()

        phone.scrollAndTap("SITE01 entrance")
        phone.see("Connecting")
        phone.goBack()
        phone.scrollAndTap("Logs")
        phone.see("Request 41 failed: connection refused")
        phone.seePart("Device: sr:")
        phone.goBack()
        phone.scrollTo("00:00:5E:00:53:01")
        phone.scrollAndTap("Open in browser")
        phone.see("/devices/sr:00000000-0000-4000-8000-000000000101")
    }
}
