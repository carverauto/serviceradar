package com.serviceradar.mobile.uitests

import android.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class RecordingTest {
    /** The stub has a gap from 20 to 30 minutes past each hour. */
    @Test
    fun playsUpToAGapAndGoesOnAfterIt() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.tap("SITE01 entrance")
        phone.tap("Recordings")
        // A whole one, whatever the time is now.
        phone.tap("Previous day")
        phone.scrollTo("Timeline")

        val places = phone.placesOfButtons()
        // The buttons are not equally large, so their middles can differ by a rounded pixel.
        assertTrue("not in one line: $places", places.max() - places.min() <= 2)
        // Only a player that plays gets from there to the gap.
        phone.setProgress("Timeline", secondsOfDay(minute = 19, second = 55))
        phone.seePart("12:19:5")
        assertEquals("the first time moves no button", places, phone.placesOfButtons())
        phone.scrollAndTap("Play")
        phone.seePart("Go to 12:30")
        phone.screenshot("recordings-gap")
        phone.tap(phone.seePart("Go to 12:30").label)
        phone.see("Pause")
        phone.seePart("12:30:")
        phone.seeGreenBar()
        phone.screenshot("recordings-playing")

        phone.tap("Pause")
        phone.scrollAndTap("Next recording")
        phone.seePart("1:30:00")
        phone.seeGreenBar()
        phone.scrollAndTap("Go to time")
        // The hour is the first field. The minutes stay.
        phone.write("3")
        phone.tap("OK")
        phone.seePart("3:30:00")
    }

    /** How far each one is below the choice of the day, however far the user has scrolled. */
    private fun Phone.placesOfButtons(): List<Int> {
        val day = see("Previous day").bounds.centerY()
        return listOf("Previous recording", "Play", "Next recording").map { see(it).bounds.centerY() - day }
    }

    /** In the middle of what every camera of the stub sees. The app's own green is darker. */
    private fun Phone.seeGreenBar() = waitUntil("a picture of the recording") {
        find("Recording of SITE01 entrance")?.let { picture ->
            screen.shows(picture.bounds) { Color.green(it) > 140 && Color.red(it) < 60 && Color.blue(it) < 60 }
        } == true
    }

    private fun secondsOfDay(minute: Int, second: Int): Float = (minute * 60 + second) / (24 * 60 * 60f)
}
