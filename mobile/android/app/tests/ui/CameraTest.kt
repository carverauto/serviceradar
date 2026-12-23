package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private const val ENTRANCE = "SITE01 entrance"

/** The stub sends no video, so a live camera gets as far as "Connecting". */
class CameraTest {
    @Test
    fun pagesFiltersAndSearchesTheCameras() {
        val phone = Phone().openCameras()
        phone.seePart("Picture from ")

        // Not on the first page, so only the server can find it.
        phone.write("gate 21")
        phone.see("SITE01 gate 21")
        assertNull(phone.find(ENTRANCE))
        phone.write("nothing like this")
        phone.see("No cameras match.")

        StubServer.fail(StubServer.queriesOf("camera_sources"))
        phone.write("gate 14")
        phone.see("localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("cameras-failed")
        phone.tap("Try again")
        phone.see("SITE01 gate 14")

        phone.write("")
        phone.see(ENTRANCE)
        phone.choose("Availability", "Unavailable")
        phone.see("Availability: Unavailable")
        phone.see("SITE01 gate 12")
        phone.see("No picture. The agent of this camera is offline.")
        assertNull(phone.find(ENTRANCE))
        phone.choose("Availability: Unavailable", "Any")
        phone.choose("Vendor", "Example Corp")
        phone.see("Vendor: Example Corp")
        phone.see("SITE01 gate 02")
        assertNull(phone.find(ENTRANCE))
        phone.choose("Vendor: Example Corp", "Any")
        phone.see(ENTRANCE)
        phone.scrollTo("SITE01 gate 24")
        assertEquals(setOf(null, "20"), StubServer.pagesOf("camera_sources").toSet())
    }

    @Test
    fun closesLiveViewWhenTheUserLeaves() {
        val phone = Phone().openCameras()
        phone.tap(ENTRANCE)
        phone.see("Connecting")
        phone.waitForLive(session = 1)
        phone.goBack()
        phone.waitUntil("the end of live view after going back") { StubServer.live().all { it.isClosed } }

        phone.tap(ENTRANCE)
        phone.waitForLive(session = 2)
        phone.leaveApp()
        phone.waitUntil("the app in the background") { !UiTests.running.isAppStarted }
        phone.returnToApp()
        // A session that had stayed open would be used again.
        phone.waitForLive(session = 3)
        phone.tap("Recordings")
        phone.waitUntil("the end of live view after another part") { StubServer.live().all { it.isClosed } }
        assertEquals(3, StubServer.live().size)
    }

    @Test
    fun saysWhyThereIsNoLivePicture() {
        val phone = Phone().openCameras()
        phone.tap("SITE01 gate 02")
        phone.see("assigned agent is offline")
        phone.goBack()

        StubServer.changeLive("in_use", 16)
        phone.tap(ENTRANCE)
        phone.see("You are already watching as many live cameras as you are allowed. Close one to open another.")
        phone.screenshot("camera-refused")
        StubServer.changeLive("in_use", 0)
        phone.tap("Try again")
        phone.see("Connecting")
        phone.goBack()

        // The list still has it.
        phone.see(ENTRANCE)
        StubServer.removeCamera(StubServer.ENTRANCE)
        phone.tap(ENTRANCE)
        phone.see("This camera was removed, so it has no live view. Its retained recordings stay available.")
    }

    @Test
    fun keepsStillsAndRecordingsWithoutLiveView() {
        val phone = Phone().reset()
        StubServer.changeLive("available", false)
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.tap(ENTRANCE)
        phone.see("Live view is turned off on this installation.")
        phone.seePart("Picture from ")
        assertNull(phone.find("Try again"))
        phone.tap("Recordings")
        // Shortly after midnight today has none.
        phone.tap("Previous day")
        phone.see("Timeline")
        assertTrue(StubServer.live().isEmpty())
    }

    @Test
    fun keepsTheListNextToACameraOnATablet() {
        val phone = Phone(Look.TABLET).openCameras()
        phone.tap(ENTRANCE)
        phone.waitForLive(session = 1)
        phone.tap("SITE01 gate 04")
        phone.waitForLive(session = 2)
        phone.waitUntil("the end of the first camera") { StubServer.live().first().isClosed }
        // One step, and not through the first camera.
        phone.goBack()
        phone.seeNoLonger("Recordings")
        phone.see(ENTRANCE)
    }

    private fun Phone.openCameras(): Phone {
        reset()
        signInFromStart()
        openTab("Cameras")
        see(ENTRANCE)
        return this
    }

    /** Until the app has a viewer in its session of this number, and in no later one. */
    private fun Phone.waitForLive(session: Int) = waitUntil("live session $session") {
        StubServer.live().let { it.size == session && it.last().isWatched }
    }
}
