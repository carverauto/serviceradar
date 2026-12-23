package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Test

class AlertTest {
    @Test
    fun snoozesAcknowledgesAndResolvesAnAlert() {
        val phone = Phone().reset()
        phone.signInFromStart()
        // The bell on Home.
        phone.tap("Alerts")
        phone.see("Status: Open")
        phone.tap(CPU)
        phone.tap("Acknowledge")
        phone.see("Acknowledged.")
        phone.seeNoLonger("Snooze")

        // The app does not send it again by itself.
        StubServer.fail("${StubServer.ALERTS}/00000000-0000-4000-8000-300000000001/resolve")
        phone.resolve()
        phone.see("Not resolved. localhost:8443 cannot answer right now. Try again in a moment.")
        phone.resolve()
        phone.see("Resolved.")
        phone.seeNoLonger("Resolve")
        // Below the user who acknowledged it and the one who resolved it.
        phone.scrollTo("Alert ID")
        assertEquals(2, phone.screen.items().count { "by operator@example.com" in it.label })
        phone.goBack()

        phone.see("Status: Open")
        phone.swipe(from = 0.45, to = 0.85)
        phone.seeNoLonger(CPU)
        phone.tap("Disk is almost full on host02.example.com")
        phone.tap("Clear snooze")
        phone.see("The snooze was cleared.")
        phone.tap("Snooze")
        phone.tap("1 hour")
        phone.see("Clear snooze")
        phone.seePart("Snoozed until ")
        val snooze = StubServer.requests().last { it.path.endsWith("/snooze") }
        assertEquals("1h", snooze.body?.getString("duration"))
        phone.goBack()

        phone.choose("Status: Open", "Resolved", first = "All")
        phone.see("Status: Resolved")
        phone.see(CPU)
    }

    private fun Phone.resolve() {
        tap("Resolve")
        see("Resolve this alert?")
        tap("Resolve")
        seeNoLonger("Resolve this alert?")
    }

    private companion object {
        const val CPU = "CPU usage is high on host01.example.com"
    }
}
