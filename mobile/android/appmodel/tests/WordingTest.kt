package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiException
import org.junit.Assert.assertEquals
import org.junit.Test

class WordingTest {
    private fun wait(seconds: Long?) = ApiException.ServerUnavailable(seconds).message("host01.example.com")
        .removePrefix("host01.example.com cannot answer right now. ")

    @Test
    fun aBusyServerSaysHowLongToWait() {
        assertEquals("Try again in a moment.", wait(null))
        assertEquals("Try again in a minute.", wait(0))
        assertEquals("Try again in a minute.", wait(60))
        assertEquals("Try again in 2 minutes.", wait(61))
        assertEquals("Try again in 60 minutes.", wait(3600))
    }

    @Test
    fun aRefusedRequestShowsTheReasonOfTheServer() {
        val reason = "Unknown field: ipp"
        assertEquals(reason, ApiException.Rejected(reason).message("host01.example.com"))
        // This one is a code and not a sentence.
        val noStore = ApiException.Rejected("starrocks_required")
        val about = { query: String -> noStore.message("host01.example.com", query) }
        assertEquals("This installation keeps no flows.", about("IN:flows time:last_1h"))
        assertEquals("This installation does not keep this data.", about("in:exposure_incidents"))
    }
}
