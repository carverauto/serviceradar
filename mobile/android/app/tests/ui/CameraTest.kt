package com.serviceradar.mobile.uitests

import android.graphics.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private const val ENTRANCE = "SITE01 entrance"
private const val OFFLINE = "SITE01 gate 02"

/** The stub sends no video, so a live camera gets as far as "Connecting". */
class CameraTest {
    @Test
    fun pagesFiltersAndSearchesTheCameras() {
        val phone = Phone().reset()
        phone.signInFromStart()
        // Later, a refresh could send a query and take the failure.
        // The numbers are first, and the list stands in for them.
        repeat(2) { StubServer.fail(StubServer.queriesOf("camera_sources")) }
        phone.openTab("Cameras")
        phone.see("localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("cameras-failed")
        phone.tap("Try again")
        // Those that are not online come first, with the time when they were there last.
        phone.see(OFFLINE)
        phone.seePart("Last active ")
        phone.scrollTo(ENTRANCE)
        phone.waitUntil("the still of the entrance") {
            val tile = phone.tileOf(ENTRANCE)
            phone.screen.items().any { it.label.endsWith(" ago") && tile.contains(it.bounds) }
        }

        // Not on the screen, so only the server can find it.
        phone.tap("Search")
        phone.write("gate 21")
        phone.see("SITE01 gate 21")
        assertNull(phone.find(OFFLINE))
        phone.write("nothing like this")
        phone.see("No cameras match.")
        phone.write("gate")
        phone.see(OFFLINE)
        phone.scrollTo("SITE01 gate 24")
        assertEquals(setOf(null, "20"), StubServer.pagesOf("camera_sources").toSet())
        phone.tap("End search")

        // It leads from the end of the list back to the field.
        phone.tap("Search")
        phone.see(OFFLINE)
        phone.choose("Availability", "Online")
        phone.see("Availability: Online")
        phone.see(ENTRANCE)
        assertNull(phone.find(OFFLINE))
        phone.choose("Availability: Online", "Any")
        phone.choose("Vendor", "Example Vendor")
        phone.see("Vendor: Example Vendor")
        phone.see(ENTRANCE)
        assertNull(phone.find(OFFLINE))
        phone.tap("End search")
        phone.see(OFFLINE)
    }

    /** The name is a part of the tile, which is what the user taps. */
    private fun Phone.tileOf(name: String): Rect {
        val tile = generateSequence(see(name).node) { it.parent }.first { it.isClickable }
        return Rect().also(tile::getBoundsInScreen)
    }

    @Test
    fun closesLiveViewWhenTheUserLeaves() {
        val phone = Phone().openCameras()
        phone.scrollAndTap(ENTRANCE)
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
        phone.goToARecording()
        phone.see("Back to live")
        phone.waitUntil("the end of live view with a recording") { StubServer.live().all { it.isClosed } }
        assertEquals(3, StubServer.live().size)
    }

    @Test
    fun saysWhyThereIsNoLivePicture() {
        val phone = Phone().openCameras()
        phone.tap(OFFLINE)
        phone.see("The agent of this camera is offline.")
        phone.goBack()

        phone.scrollTo(ENTRANCE)
        StubServer.fail(StubServer.LIVE)
        phone.tap(ENTRANCE)
        phone.see("The camera could not be opened.")
        // The sentence says it all.
        for (word in listOf("Not opened", "Ended")) assertNull(word, phone.find(word))
        phone.screenshot("camera-refused")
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
        phone.scrollAndTap(ENTRANCE)
        phone.see("Live view is turned off on this installation.")
        phone.seePart(" ago")
        assertNull(phone.find("Try again"))
        phone.goToARecording()
        phone.seePart("Recorded yesterday, 12:0")
        phone.tap("Back to live")
        phone.see("Live view is turned off on this installation.")
        assertTrue(StubServer.live().isEmpty())
    }

    @Test
    fun keepsTheListNextToACameraOnATablet() {
        val phone = Phone(Look.TABLET).openCameras()
        // The first one that is online opens by itself.
        phone.waitForLive(session = 1)
        phone.tap("SITE01 gate 14")
        phone.waitForLive(session = 2)
        phone.waitUntil("the end of the first camera") { StubServer.live().first().isClosed }
        phone.see(OFFLINE)
    }

    /** Shortly after midnight today has none. */
    private fun Phone.goToARecording() {
        tap("Previous day")
        scrollTo("Timeline")
        setProgress("Timeline", 5 / (24 * 60f))
    }

    private fun Phone.openCameras(): Phone {
        reset()
        signInFromStart()
        openTab("Cameras")
        see(OFFLINE)
        return this
    }

    /** Until the app has a viewer in its session of this number, and in no later one. */
    private fun Phone.waitForLive(session: Int) = waitUntil("live session $session") {
        StubServer.live().let { it.size == session && it.last().isWatched }
    }
}
