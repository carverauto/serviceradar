package com.serviceradar.mobile.core

import java.io.IOException
import java.net.URLDecoder
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.delay

/**
 * An installation with one signed-in phone. It follows the server's rotation rule:
 * the refresh token before the current one is accepted for 60 seconds while the
 * current one is unused, and any other old token ends the session.
 *
 * It also records what no correct client does in [violations].
 */
class FakeServer(private val clock: Clock) : HttpTransport {
    enum class Fault { REQUEST_LOST, RESPONSE_LOST, RATE_LIMITED, UNAVAILABLE }

    /** Each request takes the next fault, if there is one. */
    val faults = ArrayDeque<Fault>()
    val violations = mutableListOf<String>()

    /** Tells whether the client stored a token before it used it. */
    var isStored: (String) -> Boolean = { true }

    var refreshRequests = 0
        private set
    var retriesAccepted = 0
        private set
    var refreshErrorStatus: Int? = null
    var revokedToken: String? = null
        private set

    /** True once a client received the news that its session is over. */
    var saidSessionEnded = false
        private set

    private var issued = 0
    private var alive = true
    private var current = ""
    private var previous: String? = null
    private var rotatedAt = Instant.EPOCH
    private var refreshesInFlight = 0
    private val accessTokens = mutableMapOf<String, Instant>()

    /** What the phone holds after sign-in. */
    fun signIn(): Tokens {
        current = "refresh-${++issued}"
        return Tokens(newAccessToken(), current, clock.instant().plus(ACCESS_LIFETIME))
    }

    /** Access tokens stop working early, as after a change of the signing key. */
    fun dropAccessTokens() = accessTokens.clear()

    /** An administrator removes the phone. */
    fun revokeDevice() {
        alive = false
    }

    override suspend fun send(request: HttpRequest): HttpResponse {
        val path = request.url.removePrefix(ORIGIN)
        val isRefresh = path == "/oauth/token"
        if (isRefresh) startRefresh()
        try {
            val fault = faults.removeFirstOrNull()
            delay(ONE_WAY_MILLIS)
            when (fault) {
                Fault.REQUEST_LOST -> throw IOException("request lost")
                Fault.RATE_LIMITED -> return HttpResponse(429, mapOf("retry-after" to "7"), ByteArray(0))
                Fault.UNAVAILABLE -> return HttpResponse(503, emptyMap(), ByteArray(0))
                Fault.RESPONSE_LOST, null -> Unit
            }
            val response =
                when (path) {
                    "/oauth/token" -> refresh(form(request).getValue("refresh_token"))
                    "/oauth/revoke" -> revoke(form(request).getValue("token"))
                    else -> read(request)
                }
            delay(ONE_WAY_MILLIS)
            if (fault == Fault.RESPONSE_LOST) throw IOException("response lost")
            if (response.status == 400) saidSessionEnded = true
            return response
        } finally {
            if (isRefresh) refreshesInFlight--
        }
    }

    private fun startRefresh() {
        refreshRequests++
        if (++refreshesInFlight > 1) violations += "two refresh requests at once"
    }

    private fun refresh(token: String): HttpResponse {
        refreshErrorStatus?.let { return HttpResponse(it, emptyMap(), ByteArray(0)) }
        if (!isStored(token)) violations += "$token used before it was stored"
        val now = clock.instant()
        when {
            token == current -> {
                previous = current
                rotatedAt = now
            }
            token != previous -> {
                violations += "$token was replaced more than one step back"
                alive = false
            }
            now > rotatedAt.plus(RETRY_WINDOW) -> alive = false
            else -> retriesAccepted++
        }
        if (!alive) return json(400, """{"error":"invalid_grant","error_description":"ended"}""")
        // A retry also lands here: its new token replaces the unused successor.
        current = "refresh-${++issued}"
        return json(
            200,
            """{"access_token":"${newAccessToken()}","token_type":"Bearer",""" +
                """"expires_in":${ACCESS_LIFETIME.seconds},"refresh_token":"$current","scope":"mobile"}""",
        )
    }

    private fun revoke(token: String): HttpResponse {
        revokedToken = token
        alive = false
        return HttpResponse(200, emptyMap(), ByteArray(0))
    }

    private fun read(request: HttpRequest): HttpResponse {
        val token = request.headers.getValue("Authorization").removePrefix("Bearer ")
        if (!isStored(token)) violations += "$token used before it was stored"
        val valid = alive && accessTokens[token]?.isAfter(clock.instant()) == true
        return if (valid) json(200, "{}") else json(401, """{"error":"invalid_token"}""")
    }

    private fun newAccessToken(): String =
        "access-$issued".also { accessTokens[it] = clock.instant().plus(ACCESS_LIFETIME) }

    private fun json(status: Int, text: String) = HttpResponse(status, emptyMap(), text.toByteArray())

    companion object {
        const val ORIGIN = "https://host01.example.com"
        const val ONE_WAY_MILLIS = 1_000L
        val ACCESS_LIFETIME: Duration = Duration.ofSeconds(300)
        val RETRY_WINDOW: Duration = Duration.ofSeconds(60)

        /** The fields of a form request. */
        fun form(request: HttpRequest): Map<String, String> =
            checkNotNull(request.body).decodeToString().split("&").associate {
                it.substringBefore("=") to URLDecoder.decode(it.substringAfter("="), "UTF-8")
            }
    }
}
