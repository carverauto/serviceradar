package com.serviceradar.mobile.uitests

import android.graphics.Color
import android.graphics.Rect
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
        phone.seePicture(minute = 30)
        phone.screenshot("recordings-playing")

        phone.tap("Pause")
        // Each jump goes to a picture that differs from the one before.
        phone.setProgress("Timeline", secondsOfDay(minute = 65, second = 2))
        phone.seePart("1:05:0")
        phone.seePicture(minute = 5)
        phone.scrollAndTap("Go to time")
        // The hour is the first field. The minutes stay.
        phone.write("3")
        phone.tap("OK")
        phone.seePart("3:05:00")
        phone.seePicture(minute = 5, step = 0)
        phone.scrollAndTap("Next recording")
        phone.seePart("3:30:00")
        phone.seePicture(minute = 30, step = 0)
    }

    /** How far each one is below the choice of the day, however far the user has scrolled. */
    private fun Phone.placesOfButtons(): List<Int> {
        val day = see("Previous day").bounds.centerY()
        return listOf("Previous recording", "Play", "Next recording").map { see(it).bounds.centerY() - day }
    }

    /**
     * Waits for the picture of this minute of the hour, as `camera_picture.py` draws it: a white box in the lower half
     * takes a step every three minutes, and one in the upper half with each picture. The [step] of that one is only
     * known while the player is paused.
     */
    private fun Phone.seePicture(minute: Int, step: Int? = null) = waitUntil("the picture of minute $minute") {
        val picture = find("Recording of SITE01 entrance")?.bounds
        picture != null &&
            hasBox(picture, minute / 3, LOWER_BOX) &&
            (step == null || hasBox(picture, step, UPPER_BOX))
    }

    /** The boxes are the only plain white. The brightest colour bar is grey. */
    private fun Phone.hasBox(picture: Rect, column: Int, middle: Float): Boolean {
        val width = picture.width() / BOX_COLUMNS
        val (left, y) = picture.left + column * width to picture.top + (picture.height() * middle).toInt()
        return screen.shows(Rect(left, y, left + width, y)) { pixel ->
            listOf(Color.red(pixel), Color.green(pixel), Color.blue(pixel)).all { it > WHITE }
        }
    }

    private fun secondsOfDay(minute: Int, second: Int): Float = (minute * 60 + second) / (24 * 60 * 60f)

    private companion object {
        const val BOX_COLUMNS = 20

        /** The middle of a box, as a part of the height. */
        const val LOWER_BOX = 144f / 180
        const val UPPER_BOX = 80f / 180
        const val WHITE = 225
    }
}
