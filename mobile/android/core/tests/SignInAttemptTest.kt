package com.serviceradar.mobile.core

import java.net.URI
import java.net.URLDecoder
import java.util.Random
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SignInAttemptTest {
    // The verifier and its challenge are the example in RFC 7636, appendix B.
    private val attempt = SignInAttempt("state 1+&=", "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    private val installationId = UUID.fromString("00000000-0000-4000-8000-000000000001")

    private fun url(deviceName: String) =
        attempt.authorizationUrl(INSTALLATION, ENDPOINTS, installationId, deviceName)

    private fun deviceNameSent(name: String) =
        URLDecoder.decode(url(name).substringAfter("device_name="), "UTF-8")

    @Test
    fun buildsTheAuthorizationUrl() {
        assertEquals(
            "https://host01.example.com/oauth/authorize?response_type=code&client_id=serviceradar-mobile" +
                "&redirect_uri=com.serviceradar.mobile%3A%2Foauth%2Fcallback&scope=mobile" +
                "&state=state%201%2B%26%3D" +
                "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256" +
                "&installation_id=00000000-0000-4000-8000-000000000001&device_name=Zo%C3%AB%27s%20phone%20%26%20co",
            URI(url("Zoë's phone & co")).toString(),
        )
    }

    @Test
    fun sendsADeviceNameTheServerAccepts() {
        assertEquals("My phone", deviceNameSent(" My\n phone\u0000 "))
        assertEquals("Android device", deviceNameSent("\t"))
        assertEquals("a".repeat(120), deviceNameSent("a".repeat(121)))
        // The limit falls inside the last character, which takes two units.
        assertEquals("a".repeat(119), deviceNameSent("a".repeat(119) + "\uD83D\uDCF1"))
    }

    @Test
    fun everyAttemptHasItsOwnSecrets() {
        val first = SignInAttempt.start(Random(1))
        assertEquals(first.codeVerifier, SignInAttempt.start(Random(1)).codeVerifier)

        val attempts = listOf(first, SignInAttempt.start(), SignInAttempt.start())
        val secrets = attempts.flatMap { listOf(it.state, it.codeVerifier) }
        assertEquals(secrets.size, secrets.toSet().size)
        // RFC 7636 asks for 43 to 128 of these characters.
        assertTrue(secrets.all { Regex("[A-Za-z0-9._~-]{43,128}").matches(it) })
    }

    @Test
    fun anAttemptNeedsItsSecrets() {
        // What an app reads from storage that lost the values.
        for ((state, verifier) in listOf("" to attempt.codeVerifier, "state-1" to "", "state-1" to "a".repeat(42))) {
            assertThrows(IllegalArgumentException::class.java) { SignInAttempt(state, verifier) }
        }
    }

    @Test
    fun readsTheCode() {
        val callback = "${SignInAttempt.REDIRECT_URI}?code=a%2Bb&state=state%201%2B%26%3D&iss=x"
        assertEquals("a+b", attempt.codeFrom(callback))
        val untidy = "${SignInAttempt.REDIRECT_URI}?&code=%C3%A9&&&state=state+1%2B%26%3D&"
        assertEquals("é", attempt.codeFrom(untidy))
    }

    @Test
    fun reportsARefusal() {
        val query = "error=access_denied&error_description=Not+now&state=state+1%2B%26%3D"
        val callback = "${SignInAttempt.REDIRECT_URI}?$query"
        val refusal = assertThrows(SignInException.Refused::class.java) { attempt.codeFrom(callback) }
        assertEquals("access_denied", refusal.error)
        assertEquals("Not now", refusal.description)
    }

    @Test
    fun refusesAnswersToOtherAttempts() {
        for (query in listOf("code=a&state=state-2", "code=a", "code=a&state=", "error=access_denied&state=state-2")) {
            assertThrows(query, SignInException.StateMismatch::class.java) {
                attempt.codeFrom("${SignInAttempt.REDIRECT_URI}?$query")
            }
        }
    }

    @Test
    fun refusesMalformedCallbacks() {
        val state = "state=state+1%2B%26%3D"
        val callbacks =
            listOf(
                "https://host01.example.com/oauth/callback?code=a&$state",
                "com.serviceradar.other:/oauth/callback?code=a&$state",
                "com.serviceradar.mobile:/oauth/callback/more?code=a&$state",
                "com.serviceradar.mobile://oauth/callback?code=a&$state",
                "com.serviceradar.mobile:/oauth/callback",
                "${SignInAttempt.REDIRECT_URI}?code=a&$state#code=b",
                "${SignInAttempt.REDIRECT_URI}?code=a&code=b&$state",
                "${SignInAttempt.REDIRECT_URI}?code=a&$state&state=other",
                "${SignInAttempt.REDIRECT_URI}?code=a&error=access_denied&$state",
                "${SignInAttempt.REDIRECT_URI}?code=&$state",
                "${SignInAttempt.REDIRECT_URI}?code=a&error=&$state",
                "${SignInAttempt.REDIRECT_URI}?code=&error=access_denied&$state",
                "${SignInAttempt.REDIRECT_URI}?$state",
                "${SignInAttempt.REDIRECT_URI}?code=%zz&$state",
                "${SignInAttempt.REDIRECT_URI}?code=%+1&$state",
                "${SignInAttempt.REDIRECT_URI}?$state&code=%4",
                "${SignInAttempt.REDIRECT_URI}?code=%FF&$state",
                "${SignInAttempt.REDIRECT_URI}?code=é&$state",
            )
        for (callback in callbacks) {
            assertThrows(callback, SignInException.MalformedCallback::class.java) { attempt.codeFrom(callback) }
        }
    }
}
