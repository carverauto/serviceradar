package com.serviceradar.mobile.core

import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestCoroutineScheduler

val DISCOVERY_JSON =
    """
    {"product":"serviceradar","api_level":1,
     "sign_in":{"available":true,"reason":null},
     "oauth":{"client_id":"serviceradar-mobile","scope":"mobile",
              "redirect_uri":"com.serviceradar.mobile:/oauth/callback",
              "authorization_path":"/oauth/authorize","token_path":"/oauth/token",
              "revocation_path":"/oauth/revoke"}}
    """.trimIndent()

val INSTALLATION = InstallationAddress.parse("host01.example.com")

val ENDPOINTS = Discovery.decode(DISCOVERY_JSON.toByteArray()).oauth

/** Follows the virtual time of a coroutine test. */
@OptIn(ExperimentalCoroutinesApi::class)
class VirtualClock(private val scheduler: TestCoroutineScheduler) : Clock() {
    override fun instant(): Instant = Instant.ofEpochMilli(scheduler.currentTime)

    override fun getZone(): ZoneId = ZoneOffset.UTC

    override fun withZone(zone: ZoneId): Clock = this
}

fun session(transport: HttpTransport, store: TokenStore, scope: CoroutineScope, clock: Clock): Session {
    val api = ApiClient(INSTALLATION, transport)
    return Session(api, OAuthClient(api, ENDPOINTS, clock), store, scope, clock)
}
