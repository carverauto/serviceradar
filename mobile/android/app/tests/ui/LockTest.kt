package com.serviceradar.mobile.uitests

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Test

/** The runner starts the app anew before and after it, because a lock that stays would stop every other test. */
class LockTest {
    private val phone = Phone()

    @After
    fun takeThePinAway() = phone.clearPin()

    @Test
    fun hidesTheAppUntilItIsUnlocked() {
        phone.clearPin()
        phone.reset().signInFromStart()
        phone.openAccountMenu("Switch installation")
        phone.choose("App lock", "Immediately", first = "After 1 minute")
        phone.see("No device passcode")
        phone.tap("OK")
        phone.setPin()
        phone.choose("App lock", "Immediately", first = "After 1 minute")
        phone.typePin()
        phone.see("Immediately")
        phone.screenshot("lock-setting")
        phone.tap("Back")

        phone.openTab("Devices")
        phone.write("host4")
        phone.tap("host42.example.com")
        phone.see("Access point 42")
        leaveAndFindItLocked()
        unlock()
        phone.see("Access point 42")
        phone.goBack()
        phone.see("host4")
        phone.see("host43.example.com")

        // A dialog and a sheet are windows of their own.
        phone.openTab("Home")
        phone.tap("Alerts")
        phone.tap("CPU usage is high on host01.example.com")
        phone.tap("Resolve")
        phone.see("Resolve this alert?")
        leaveAndFindItLocked()
        unlock()
        phone.see("Resolve this alert?")
        phone.tap("Cancel")
        phone.seeNoLonger("Resolve this alert?")

        phone.openTab("Dashboards")
        phone.scrollAndTap("Site map")
        phone.scrollAndTap("Show as list")
        phone.see("Sites (8)")
        leaveAndFindItLocked()
        unlock()
        phone.see("Sites (8)")
        phone.closeSheet("Sites (8)")

        // A map has a network client of its own, and tries again and again.
        phone.goBack()
        StubServer.fail(StubServer.TILES, always = true)
        phone.openMap("Terminal map", MapColor.OK)
        phone.waitUntil("a request for a tile") { tiles() > 0 }
        leaveAndFindItLocked()
        val tilesBefore = tiles()
        // The usual look is the last one, and stays.
        for (look in Look.entries.reversed()) {
            val same = Phone(look)
            same.changeLook()
            same.see(TITLE)
            same.screenshot("locked")
        }
        unlock()
        phone.waitUntil("a request for a tile after the unlock") { tiles() > tilesBefore }

        phone.openTab("Devices")
        phone.openAccountMenu("Switch installation")
        phone.choose("App lock", "Off", first = "After 1 minute")
        phone.typePin()
        phone.see("Off")
        leaveAndReturn()
        phone.see("App lock")
    }

    private fun tiles(): Int = StubServer.requests().count { it.path.startsWith(StubServer.TILES) }

    private fun leaveAndReturn() {
        phone.leaveApp()
        // The app locks when it learns that it is gone, which is some time later.
        phone.waitUntil("the app has stopped") { !UiTests.running.isAppStarted }
        phone.returnToApp()
    }

    private fun leaveAndFindItLocked() {
        val asked = bootstraps()
        leaveAndReturn()
        // The app asks for the PIN once by itself. Leaving again ends that, so that nothing covers the lock.
        phone.seePinPage()
        val before = StubServer.requests().size
        leaveAndReturn()
        phone.see(TITLE)
        assertEquals(
            setOf(TITLE, "Use your face, fingerprint or device passcode to go on.", "Unlock"),
            phone.screen.textsOfTheApp(),
        )
        assertEquals(emptyList<String>(), StubServer.requests().drop(before).map { it.path })
        assertEquals("the app has not waited for the PIN", asked, bootstraps())
    }

    private fun unlock() {
        val asked = bootstraps()
        phone.tap("Unlock")
        phone.typePin()
        phone.waitUntil("the app asks the server again") { bootstraps() > asked }
    }

    private fun bootstraps(): Int = StubServer.requests().count { it.path == StubServer.BOOTSTRAP }

    private companion object {
        const val TITLE = "ServiceRadar is locked"
    }
}
