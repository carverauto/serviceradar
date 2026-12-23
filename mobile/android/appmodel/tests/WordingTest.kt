package com.serviceradar.mobile.appmodel

import org.junit.Assert.assertEquals
import org.junit.Test

class WordingTest {
    private fun wait(seconds: Long?) = Failure(Problem.SERVER_UNAVAILABLE, seconds).message("host01.example.com")
        .removePrefix("host01.example.com cannot answer right now. ")

    @Test
    fun aBusyServerSaysHowLongToWait() {
        assertEquals("Try again in a moment.", wait(null))
        assertEquals("Try again in a minute.", wait(0))
        assertEquals("Try again in a minute.", wait(60))
        assertEquals("Try again in 2 minutes.", wait(61))
        assertEquals("Try again in 60 minutes.", wait(3600))
    }
}
