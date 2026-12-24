package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Test

class ObserveTest {
    @Test
    fun filtersLogsAndOpensTheTraceOfOne() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Observe")
        phone.see("Flows need StarRocks on this installation.")
        // It leads nowhere, so the menu is still there.
        phone.tap("Flows")

        phone.tap("Logs")
        phone.see("Request 3 was answered")
        assertEquals(emptyList<String?>(), StubServer.pagesOf("flows"))
        phone.choose("Severity", "Errors")
        phone.see("Severity: Errors")
        phone.seeNoLonger("Request 3 was answered")
        phone.tap("Request 1 failed: connection refused")
        phone.seePart("while calling 192.0.2.20:8443")
        phone.see("checkout-api")

        phone.scrollAndTap("Open trace")
        phone.see("POST /orders/1")
        phone.scrollAndTap("SELECT stock")
        phone.see("Parent span")
        phone.tap("OK")
        phone.scrollAndTap("Logs of this trace")
        phone.seePart("Trace: a0000")
        phone.see("Request 1 failed: connection refused")

        phone.goBack()
        phone.see("Trace")
        phone.goBack()
        phone.see("Log")
        phone.goBack()
        phone.see("Severity: Errors")
    }

    @Test
    fun showsEventsTracesAndMetrics() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Observe")

        phone.tap("Events")
        phone.see("Configuration changed on host02.example.com")
        phone.choose("Severity", "High and above")
        phone.seeNoLonger("Configuration changed on host02.example.com")
        phone.tap("Login failed on host01.example.com")
        phone.see("Failure")
        phone.goBack()
        phone.see("Severity: High and above")
        phone.goBack()

        phone.tap("Traces")
        phone.see("POST /orders/2")
        phone.choose("Errors", "With errors")
        phone.seeNoLonger("POST /orders/2")
        phone.see("POST /orders/1")
        phone.goBack()

        phone.tap("Metrics")
        phone.see("POST /orders/1")
        phone.choose("Speed", "Slow only")
        phone.seeNoLonger("POST /orders/1")
        phone.see("POST /orders/2")
    }

    @Test
    fun showsFlowsWhereThereIsStarRocks() {
        val phone = Phone().reset()
        StubServer.addStarRocks()
        phone.signInFromStart()
        phone.openTab("Observe")
        phone.tap("Flows")
        phone.see("192.0.2.1:50001 to 198.51.100.7:443")
        phone.screenshot("flows")

        phone.choose("Direction", "Inbound")
        phone.seeNoLonger("192.0.2.1:50001 to 198.51.100.7:443")
        phone.tap("198.51.100.8:50002 to 192.0.2.2:443")
        phone.see("inbound")
        phone.scrollTo("orders-api")
        phone.scrollAndTap("Open device")
        phone.see("Router 2")
    }

    @Test
    fun aFailedPageOfAListCanBeTriedAgain() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Observe")
        // Before the list opens, which can ask for its second page at once.
        StubServer.fail(StubServer.queriesOf("logs", cursor = "20"))
        phone.tap("Logs")
        phone.see("Request 1 failed: connection refused")

        // The rows stay, and the user learns at their end why there are no more.
        phone.scrollTo("localhost:8443 cannot answer right now.")
        phone.screenshot("next-page-failed")
        phone.tap("Try again")
        phone.scrollTo("Request 21 failed: connection refused")
        assertEquals(2, StubServer.pagesOf("logs").count { it == "20" })
    }
}
