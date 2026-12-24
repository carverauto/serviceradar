package com.serviceradar.mobile.uitests

import android.graphics.Color
import android.graphics.Rect
import org.junit.Test

class RecordingTest {
    /** The stub has a gap from 20 to 30 minutes past each hour. */
    @Test
    fun playsUpToAGapAndGoesOnAfterIt() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.scrollAndTap("SITE01 entrance")
        // A whole one, whatever the time is now.
        phone.tap("Previous day")
        phone.scrollTo("Timeline")

        // Only a player that plays gets from there to the gap.
        phone.setProgress("Timeline", secondsOfDay(minute = 19, second = 50))
        phone.tap("Play")
        phone.see("Pause")
        phone.seePart("Go to 12:30")
        phone.screenshot("recordings-gap")
        phone.tap(phone.seePart("Go to 12:30").label)
        phone.see("Pause")
        phone.seePart("12:30:")
        phone.seePicture(minute = 30)
        phone.screenshot("recordings-playing")

        phone.tap("Pause")
        // Each jump goes to a picture that differs from the one before.
        phone.scrollUpTo("Timeline")
        phone.setProgress("Timeline", secondsOfDay(minute = 65, second = 2))
        phone.seePart("1:05:0")
        phone.seePicture(minute = 5)
        // The day moves to that hour, near its end.
        phone.seeNoLonger("Timeline")
        phone.scrollUpTo("Go to time")
        phone.tap("Go to time")
        // The hour is the first field. The minutes stay.
        phone.write("3")
        phone.tap("OK")
        phone.seePart("3:05:00")
        phone.seePicture(minute = 5, step = 0)
        phone.tap("Next recording")
        phone.seePart("3:30:00")
        phone.seePicture(minute = 30, step = 0)
        phone.tap("Forward 10 seconds")
        phone.seePart("3:30:10")
        phone.seePicture(minute = 30, step = 10)
        phone.tap("Back 10 seconds")
        phone.seePart("3:30:00")
        phone.seePicture(minute = 30, step = 0)
    }

    /** Below the picture, which stays where it is. */
    private fun Phone.scrollUpTo(label: String) {
        repeat(MOST_SWIPES) {
            if (find(label) != null) return
            swipe(from = 0.55, to = 0.85)
        }
        see(label)
    }

    /**
     * Waits for the picture of this minute of the hour, as `camera_picture.py` draws it: a white box in the lower half
     * takes a step every three minutes, and one in the upper half with each picture, five times a second. The [step] of
     * that one is only known while the player is paused.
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
        /** Each one moves the day by two hours at least. */
        const val MOST_SWIPES = 20

        const val BOX_COLUMNS = 20

        /** The middle of a box, as a part of the height. */
        const val LOWER_BOX = 144f / 180
        const val UPPER_BOX = 80f / 180
        const val WHITE = 225
    }
}
