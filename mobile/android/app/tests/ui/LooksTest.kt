package com.serviceradar.mobile.uitests

import org.junit.Test

/** Pictures of every screen for people to look at. That each screen works is up to the other tests. */
class LooksTest {
    @Test
    fun light() = tour(Look.LIGHT)

    @Test
    fun dark() = tour(Look.DARK)

    @Test
    fun largestText() = tour(Look.LARGEST_TEXT)

    @Test
    fun tablet() = tour(Look.TABLET)

    private fun tour(look: Look) {
        val phone = Phone(look).reset()
        phone.see("Connect")
        phone.screenshot("connect")
        phone.connect(StubServer.DEAD_ADDRESS)
        phone.seePart("localhost:9 cannot be reached.")
        phone.screenshot("connect-refused")

        phone.connect(StubServer.ADDRESS)
        phone.see("Sign in to localhost:8443")
        phone.screenshot("sign-in")
        phone.signIn { phone.screenshot("browser") }

        phone.see(SIGNED_IN)
        phone.screenshot("signed-in")
        phone.openAccountMenu("Switch installation")
        phone.scrollTo("App lock")
        phone.screenshot("app-lock")
    }
}
