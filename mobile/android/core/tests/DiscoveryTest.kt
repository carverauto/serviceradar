package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.IncompatibleInstallationException.Problem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class DiscoveryTest {
    private fun decode(old: String = "", new: String = ""): Discovery {
        require(old in DISCOVERY_JSON) { "nothing to replace: $old" }
        return Discovery.decode(DISCOVERY_JSON.replace(old, new).toByteArray())
    }

    private fun problem(old: String, new: String): Problem =
        assertThrows("$old -> $new", IncompatibleInstallationException::class.java) { decode(old, new) }.problem

    @Test
    fun resolvesPathsOnTheInstallation() {
        val oauth = decode("\"api_level\":1", "\"api_level\":1,\"motd\":[{}]").oauth
        val address = InstallationAddress.parse("192.0.2.10:8443")
        assertEquals("https://192.0.2.10:8443/oauth/authorize", oauth.authorizationPath.on(address))
        assertEquals("https://192.0.2.10:8443/oauth/token", oauth.tokenPath.on(address))
        assertEquals("https://192.0.2.10:8443/oauth/revoke", oauth.revocationPath.on(address))
    }

    @Test
    fun refusesPathsThatCouldLeaveTheInstallation() {
        val paths =
            listOf(
                "https://other.example.net/oauth/token",
                "//other.example.net/oauth/token",
                "@other.example.net/oauth/token",
                ".other.example.net/oauth/token",
                "/\\\\other.example.net/oauth/token",
                "/oauth/token?next=1",
                "/oauth/token#top",
                "/oauth/to ken",
                "/oauth%2Ftoken",
                "/%2e%2e/oauth/token",
                "",
            )
        for (path in paths) assertEquals(Problem.NOT_SERVICERADAR, problem("/oauth/token", path))
    }

    @Test
    fun refusesOtherDocuments() {
        assertEquals(Problem.NOT_SERVICERADAR, problem("\"serviceradar\"", "\"other\""))
        assertEquals(Problem.NOT_SERVICERADAR, problem("\"api_level\":1", "\"api_level\":\"1\""))
        assertEquals(Problem.NOT_SERVICERADAR, problem("\"available\":true", "\"available\":null"))
        val redirect = "com.serviceradar.mobile:/oauth/callback"
        assertEquals(Problem.NOT_SERVICERADAR, problem(redirect, "https://other.example.net/callback"))
    }

    @Test
    fun saysWhichSideIsTooOld() {
        assertEquals(Problem.SERVER_TOO_OLD, problem("\"api_level\":1", "\"api_level\":0"))
        // A later level may have changed everything else.
        val later = """{"product":"serviceradar","api_level":2,"login":{}}"""
        val refusal =
            assertThrows(IncompatibleInstallationException::class.java) { Discovery.decode(later.toByteArray()) }
        assertEquals(Problem.APP_TOO_OLD, refusal.problem)
    }

    @Test
    fun reportsWhySignInIsUnavailable() {
        val available = "\"available\":true,\"reason\":null"
        assertEquals(SignInStatus.AVAILABLE, decode().signIn)
        mapOf(
            "\"passive_proxy\"" to SignInStatus.PASSIVE_PROXY,
            "\"some_new_reason\"" to SignInStatus.UNAVAILABLE,
            "null" to SignInStatus.UNAVAILABLE,
        ).forEach { (reason, status) ->
            assertEquals(status, decode(available, "\"available\":false,\"reason\":$reason").signIn)
        }
    }
}
