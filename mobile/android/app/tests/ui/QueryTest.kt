package com.serviceradar.mobile.uitests

import org.junit.Assert.assertNull
import org.junit.Test

class QueryTest {
    @Test
    fun runsQueriesAndSaysWhatIsWrong() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Observe")
        phone.tap("SRQL query")

        // The editor offers the words that fit.
        phone.see("Run")
        phone.write("in:logs sev")
        phone.tap("severity:")
        phone.tap("severity:error")
        phone.see("in:logs severity:error")
        phone.tap("Run")
        phone.see("Custom query")
        phone.see("Request 1 failed: connection refused")
        assertNull(phone.find("Request 3 was answered"))
        phone.tap("Reset filters")
        phone.see("Request 3 was answered")
        phone.goBack()

        phone.runQuery("severity:error")
        phone.see("Start with what to search, for example in:logs.")
        phone.runQuery("in:nothing")
        phone.seePart("invalid request: unsupported entity 'nothing'")
        phone.tap("Edit query")

        phone.runQuery("in:logs stats:\"count() as total by severity\"")
        phone.see("INFO")
        phone.see("total: 30")
        phone.goBack()
        phone.runQuery("in:flows")
        phone.see("This needs StarRocks on this installation.")
    }

    @Test
    fun savesRenamesAndDeletesAQuery() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Observe")
        phone.tap("SRQL query")
        phone.see("Run")
        phone.write("in:devices availability:unavailable")
        phone.saveQueryAs("Hosts")
        phone.seeNoLonger(NAME_HINT)

        phone.write("in:devices availability:unknown")
        phone.saveQueryAs("Hosts")
        phone.see("Replace the saved query \"Hosts\"?")
        phone.tap("Replace")
        phone.seeNoLonger("Replace the saved query \"Hosts\"?")
        phone.tap("Back")

        phone.tap("Saved queries")
        phone.see("in:devices availability:unknown")
        assertNull(phone.find("in:devices availability:unavailable"))
        phone.tap("Rename")
        phone.see(NAME_HINT)
        phone.write("Unknown hosts")
        phone.tap("Rename")
        phone.seeNoLonger(NAME_HINT)
        phone.see("Unknown hosts")
        phone.seeNoLonger("Hosts")

        phone.tap("Unknown hosts")
        phone.see("host03.example.com")
        assertNull(phone.find("host01.example.com"))
        phone.goBack()

        phone.tap("Delete")
        phone.see("Delete the saved query \"Unknown hosts\"?")
        phone.tap("Delete")
        phone.see("No saved queries yet. Write a query and save it to see it here.")
    }

    private fun Phone.runQuery(text: String) {
        // Another screen can have a text field too.
        see("Run")
        write(text)
        tap("Run")
    }
}
