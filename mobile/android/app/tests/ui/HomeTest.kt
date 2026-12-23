package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Test

class HomeTest {
    @Test
    fun theRedBarOnOtherTabsOpensAndAcknowledgesTheAlertOfHome() {
        val phone = signedIn("outage")
        phone.see(OUTAGE)
        phone.seePart("Not acknowledged.")
        phone.scrollTo(": core-sw-01 and ups-02. Then ")

        phone.openTab("Devices")
        phone.tap(ALERT)
        phone.seePart("Critical, at Porto, for ")
        phone.goBack()
        phone.tap("Acknowledge")
        phone.seeNoLonger(ALERT)
        assertEquals(1, StubServer.countOf("acknowledge"))

        phone.openTab("Home")
        phone.see(OUTAGE)
        phone.seePart("You acknowledged it at ")
        phone.see("Resolve")
    }

    @Test
    fun acknowledgesAllCriticalAlertsAtOnce() {
        val phone = signedIn("three_sites")
        phone.see("71 devices are offline at 3 sites")
        phone.tap("Acknowledge all 3")
        // The app holds them back for some seconds, in which the user can change their mind.
        phone.waitUntil("all alerts are acknowledged") { StubServer.countOf("acknowledge") == 3 }
        phone.seePart("You acknowledged 3 alerts.")
        phone.tap("Open alerts")
        phone.see("Acknowledged by you")
    }

    @Test
    fun keepsTheLastStateWithoutAnAnswerAndTriesAgain() {
        val phone = signedIn("outage")
        phone.see(OUTAGE)
        StubServer.fail(StubServer.queriesOf("alerts"), always = true)
        phone.pullUntil(LOST) { LOST in it.label }
        phone.seePart("12 devices were offline at Porto.")
        val before = StubServer.requests().size
        phone.tap("Try again")
        phone.waitUntil("the app asks again") { StubServer.requests().size > before }
        phone.seePart(LOST)
    }

    @Test
    fun aUserWithoutDevicesAndAlertsBeginsWithTheCameras() {
        val phone = signedIn("only_cameras")
        phone.scrollTo("SITE01 entrance")
        assertEquals(null, phone.find("Alerts"))
        assertEquals(null, phone.find("Devices"))
    }

    private fun signedIn(story: String): Phone {
        val phone = Phone().reset()
        StubServer.tell(story)
        phone.signInFromStart()
        return phone
    }

    private companion object {
        const val OUTAGE = "12 devices are offline at Porto"
        const val ALERT = "core-sw-01 is offline"
        const val LOST = "No answer since "
    }
}
