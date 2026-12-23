package com.serviceradar.mobile.uitests

import org.junit.Test

/** The runner starts the app anew between the two, which a test inside the app cannot do. */
class RestartTest {
    @Test
    fun signsIn() {
        Phone().reset().signInFromStart()
    }

    @Test
    fun isStillSignedIn() {
        val phone = Phone()
        phone.returnToApp()
        phone.see("SITE01 overview")
    }
}
