package com.serviceradar.mobile.uitests

import android.graphics.Color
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
        phone.seeGreenBar()
        phone.screenshot("recordings-playing")

        phone.tap("Pause")
        phone.tap("Next recording")
        phone.seePart("1:30:00")
        phone.tap("Forward 10 seconds")
        phone.seePart("1:30:10")
        phone.tap("Back 10 seconds")
        phone.seePart("1:30:00")
        phone.seeGreenBar()
        // The day has moved to that hour, near its end.
        phone.scrollUpTo("Go to time")
        phone.tap("Go to time")
        // The hour is the first field. The minutes stay.
        phone.write("3")
        phone.tap("OK")
        phone.seePart("3:30:00")
    }

    /** Below the picture, which stays where it is. */
    private fun Phone.scrollUpTo(label: String) {
        repeat(MOST_SWIPES) {
            if (find(label) != null) return
            swipe(from = 0.55, to = 0.85)
        }
        see(label)
    }

    /** In the middle of what every camera of the stub sees. The app's own green is darker. */
    private fun Phone.seeGreenBar() = waitUntil("a picture of the recording") {
        find("Recording of SITE01 entrance")?.let { picture ->
            screen.shows(picture.bounds) { Color.green(it) > 140 && Color.red(it) < 60 && Color.blue(it) < 60 }
        } == true
    }

    private fun secondsOfDay(minute: Int, second: Int): Float = (minute * 60 + second) / (24 * 60 * 60f)

    private companion object {
        /** Each one moves the day by two hours at least. */
        const val MOST_SWIPES = 20
    }
}
