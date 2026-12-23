package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AlertTest {
    @Test
    fun acknowledgesResolvesAndSnoozesAlerts() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Alerts")
        phone.see("Open 28")
        phone.scrollAndTap(CPU)
        // The list has buttons with the same names.
        phone.see("More")
        phone.tap("Acknowledge")
        phone.see("Acknowledged.")
        phone.seeNoLonger("Snooze")

        // The app does not send it again by itself.
        StubServer.fail("${StubServer.ALERTS}/00000000-0000-4000-8000-300000000001/resolve")
        phone.tap("Resolve")
        phone.see("Not resolved. localhost:8443 cannot answer right now. Try again in a moment.")
        phone.tap("Resolve")
        phone.see("Resolved.")
        phone.seeNoLonger("Resolve")
        phone.scrollTo("History of this alert")
        phone.scrollTo("You acknowledged it")
        phone.goBack()

        // The list is still where the alert was.
        phone.see("No answer to ping on host03.example.com")
        assertNull(phone.find(CPU))
        phone.pullUntil("Also not acknowledged")
        phone.pullUntil("Snoozed 1")
        phone.tap("Snoozed 1")
        phone.tap("Disk is almost full on host02.example.com")
        phone.tap("End snooze")
        phone.see("The snooze was ended.")
        phone.tap("Snooze")
        phone.tap("1 hour")
        phone.see("End snooze")
        phone.seePart("Snoozed until ")
        val snooze = StubServer.requests().last { it.path.endsWith("/snooze") }
        assertEquals("1h", snooze.body?.getString("duration"))
        phone.goBack()

        phone.tap(phone.seePart("Resolved").label)
        phone.see(CPU)
    }

    @Test
    fun asksBeforeItResolvesTheAlertOfADeviceThatIsOffline() {
        val phone = Phone().reset()
        StubServer.tell("outage")
        phone.signInFromStart()
        phone.openTab("Alerts")
        // The red band has only one alert.
        phone.tap("Open")
        phone.resolve()
        phone.tap("Keep it open")
        phone.seeNoLonger(QUESTION)
        assertEquals(0, StubServer.countOf("resolve"))

        phone.resolve()
        phone.tap("Resolve anyway")
        phone.see("Resolved.")
        assertEquals(1, StubServer.countOf("resolve"))
    }

    @Test
    fun showsWhatHappenedAroundAnAlert() {
        val phone = Phone().reset()
        StubServer.tell("outage")
        phone.signInFromStart()
        phone.openTab("Alerts")
        phone.tap("Open")
        phone.scrollTo("12 of 31 devices are offline at Porto")
        phone.scrollTo("Logs at that time")
        phone.scrollTo("Alert raised")
        phone.scrollAndTap("All details")
        phone.scrollTo("Alert ID")
        phone.goBack()

        phone.scrollAndTap("db-02 disk is 88% full")
        phone.scrollTo("above the limit of 85% since ")
    }

    private fun Phone.resolve() {
        tap("More")
        tap("Resolve")
        see(QUESTION)
    }

    private companion object {
        const val CPU = "CPU usage is high on host01.example.com"
        const val QUESTION = "Resolve while core-sw-01 is offline?"
    }
}
