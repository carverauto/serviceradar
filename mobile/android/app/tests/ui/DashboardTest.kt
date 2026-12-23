package com.serviceradar.mobile.uitests

import org.json.JSONObject
import org.junit.Assert.assertTrue
import org.junit.Test

class DashboardTest {
    @Test
    fun homeShowsEveryKindOfPanel() {
        val phone = Phone().reset()
        phone.signInFromStart()

        // Two values side by side, then one panel after the other.
        phone.see("42")
        phone.seePart("Trend from ")
        phone.scrollTo("Gauge at 87.5%, from 0% to 100%.")
        phone.scrollTo("Availability 96%, from 0% to 100%.")
        phone.scrollTo("Area chart from ")
        phone.scrollTo("host01 port 1")
        phone.scrollTo("No answer from 192.0.2.10")
        phone.scrollTo("Only a part of the data is shown.")
        phone.scrollTo("SITE02")
        phone.scrollTo("Open in browser")
        phone.scrollTo("Flows need StarRocks on this installation")
    }

    @Test
    fun aRowOfATableShowsAllItsCells() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.scrollTo("Host: host01.example.com, Count: 3")
        phone.tap("Host: host01.example.com, Count: 3")
        phone.see("Acknowledged")
        phone.screenshot("row-details")
        phone.tap("OK")
        phone.scrollTo("Alerts by severity")
    }

    @Test
    fun changesAVariableAndTheTimeRange() {
        val phone = Phone().reset()
        phone.signInFromStart()

        phone.tap("Site: SITE01")
        phone.see("SITE02")
        phone.screenshot("variable")
        phone.tap("SITE02")
        phone.see("Site: SITE02")

        phone.tap("Rows: 10")
        phone.see("Apply")
        phone.write("25")
        phone.tap("Apply")
        phone.see("Rows: 25")

        phone.tap("Time: Default time")
        val panels = StubServer.panelRequests(StubServer.HOME).map { it.first }.toSet()
        phone.tap("Last 24 hours")
        phone.see("Time: Last 24 hours")
        assertTrue(panels.isNotEmpty())
        phone.waitUntil("every panel asked again for the new inputs") {
            val asked = StubServer.panelRequests(StubServer.HOME).filter { (_, body) -> hasNewInputs(body) }
            asked.map { it.first }.containsAll(panels)
        }
        phone.see("42")
    }

    private fun hasNewInputs(body: JSONObject): Boolean {
        val variables = body.optJSONObject("variables") ?: return false
        return variables.optString("site") == "SITE02" &&
            variables.optString("limit") == "25" &&
            body.optString("time") == "last_24h"
    }

    @Test
    fun aFailedPanelAndAFailedDashboardCanBeTriedAgain() {
        val phone = Phone().reset()
        StubServer.fail(StubServer.HOME, retryAfter = 120)
        StubServer.fail("${StubServer.HOME}/panels/devices-online/data")
        phone.signInFromStart()
        phone.see("localhost:8443 cannot answer right now. Try again in 2 minutes.")
        phone.screenshot("dashboard-failed")

        phone.tap("Try again")
        phone.see("localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("panel-failed")
        phone.tap("Try again")
        phone.see("42")
    }
}
