package com.serviceradar.mobile.uitests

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

        // Only a player that plays gets from there to the gap.
        phone.setProgress("Timeline", secondsOfDay(minute = 19, second = 55))
        phone.scrollAndTap("Play")
        phone.seePart("Go to 12:30")
        phone.screenshot("recordings-gap")
        phone.tap(phone.seePart("Go to 12:30").label)
        phone.see("Pause")
        phone.seePart("12:30:")

        phone.tap("Pause")
        phone.scrollAndTap("Next recording")
        phone.seePart("1:30:00")
        phone.scrollAndTap("Go to time")
        // The hour is the first field.
        phone.write("3")
        phone.tap("OK")
        phone.seePart("3:00:00")
    }

    private fun secondsOfDay(minute: Int, second: Int): Float = (minute * 60 + second) / (24 * 60 * 60f)
}
