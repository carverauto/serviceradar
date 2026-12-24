package com.serviceradar.mobile.uitests

import org.junit.Test

class InstallationsTest {
    @Test
    fun addsSwitchesAndRemovesInstallations() {
        val phone = Phone().reset()
        phone.signInFromStart()

        phone.openAccountMenu("Add installation")
        phone.connect(StubServer.DEAD_ADDRESS)
        phone.seePart("localhost:9 cannot be reached.")
        phone.connect(StubServer.OTHER_ADDRESS)
        phone.see("Sign in to 127.0.0.1:8443")

        phone.tap("Installations")
        phone.see("Current")
        phone.screenshot("installations")
        phone.tap(StubServer.ADDRESS)
        phone.see("SITE01 overview")

        phone.openAccountMenu("Switch installation")
        phone.removeInstallation(StubServer.OTHER_ADDRESS)
        phone.see(StubServer.ADDRESS)
        phone.tap("Back")
        phone.see("SITE01 overview")
    }
}
