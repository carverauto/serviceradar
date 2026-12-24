package com.serviceradar.mobile.uitests

import org.junit.Test

class SessionTest {
    @Test
    fun signsInWithTheBrowserAndOutAgain() {
        val phone = Phone().reset()
        phone.connect(StubServer.ADDRESS)
        phone.see("Sign in to localhost:8443")
        phone.signIn()
        phone.see("SITE01 overview")

        phone.tap("Account")
        phone.see("operator@example.com")
        phone.tap("Sign out")
        phone.see("Sign in to localhost:8443")

        // The next sign-in must not depend on anything the first one left.
        phone.signIn()
        phone.see("SITE01 overview")
    }

    @Test
    fun saysThatTheSessionEndedAndSignsInAgain() {
        val phone = Phone().reset()
        phone.signInFromStart()

        phone.leaveApp()
        StubServer.reset()
        phone.returnToApp()
        phone.seePart("Your session ended.")
        phone.screenshot("session-ended")

        phone.signIn()
        phone.see("SITE01 overview")
    }
}
