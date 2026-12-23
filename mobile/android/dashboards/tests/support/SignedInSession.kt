package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.MemoryTokenStore
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.Tokens
import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.core.session
import java.time.Instant
import kotlinx.coroutines.test.TestScope
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject

/** A session on host01.example.com that needs no refresh. */
fun TestScope.signedInSession(server: HttpTransport): Session = signedInSession(refreshToken = null, server)

/** One that can get a new token when the server refuses the first. */
fun TestScope.signedInSession(refreshToken: String?, server: HttpTransport): Session {
    val tokens = Tokens("access-1", refreshToken, expiresAt = Instant.MAX)
    return session(server, MemoryTokenStore(tokens), backgroundScope, VirtualClock(testScheduler))
}

fun ok(body: ByteArray) = HttpResponse(200, emptyMap(), body)

fun ok(json: String) = ok(json.toByteArray())

val HttpRequest.json: JsonObject
    get() = Json.parseToJsonElement(checkNotNull(body).decodeToString()).jsonObject
