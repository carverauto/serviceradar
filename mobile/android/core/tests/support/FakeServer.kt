package com.serviceradar.mobile.core

import java.io.IOException
import java.net.URLDecoder
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.delay

/**
 * An installation that one phone signs in to. Every sign-in is a grant, and a new one
 * ends the one before. It follows the server's rotation rule: the refresh token before
 * the current one is accepted for 60 seconds while the current one is unused, and any
 * other old token ends the grant.
 *
 * It also records what no correct client does in [violations].
 */
class FakeServer(private val clock: Clock) : HttpTransport {
    enum class Fault { REQUEST_LOST, RESPONSE_LOST, RATE_LIMITED, UNAVAILABLE }

    private class Grant {
        var codeUsed = false
        var alive = true
        var current = ""
        var previous: String? = null
        var rotatedAt: Instant = Instant.EPOCH

        /** The newest refresh token that reached the app. */
        var delivered: String? = null
        var refreshesInFlight = 0
        var noRefreshBefore: Instant = Instant.EPOCH
    }

    private class AccessToken(val grant: Grant, val expiresAt: Instant)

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

    /** True once a refresh was told that its session is over. A test may reset it. */
    var saidSessionEnded = false

    /** Whether the server still accepts the newest sign-in. */
    val hasLiveGrant: Boolean
        get() = grant.alive

    private var issued = 0
    private var grant = Grant().apply { alive = false }
    private val codes = mutableMapOf<String, Grant>()
    private val accessTokens = mutableMapOf<String, AccessToken>()
    private val refreshTokens = mutableMapOf<String, Grant>()

    /** The user approves the app in the browser. Returns the callback URL. */
    fun approve(state: String): String {
        grant.alive = false
        grant = Grant()
        val code = "code-${++issued}"
        codes[code] = grant
        return "${SignInAttempt.REDIRECT_URI}?code=$code&state=$state"
    }

    /** What the phone holds after sign-in. */
    fun signIn(): Tokens {
        approve("")
        grant.codeUsed = true
        val accessToken = issueTokens(grant)
        grant.delivered = grant.current
        return Tokens(accessToken, grant.current, clock.instant().plus(ACCESS_LIFETIME))
    }

    /** Access tokens stop working early, as after a change of the signing key. */
    fun dropAccessTokens() = accessTokens.clear()

    /** An administrator removes the phone. */
    fun revokeDevice() {
        grant.alive = false
    }

    /**
     * The app starts again and knows only what it stored.
     * Returns whether that made it lose tokens it had received.
     */
    fun restartApp(): Boolean {
        val grants = refreshTokens.values.toSet()
        val lost = grants.filter { it.delivered?.let(isStored) == false }
        lost.forEach { it.delivered = null }
        grants.forEach { it.noRefreshBefore = Instant.EPOCH }
        return lost.isNotEmpty()
    }

    override suspend fun send(request: HttpRequest): HttpResponse {
        val path = request.url.removePrefix(ORIGIN)
        val form = if (request.method == HttpRequest.Method.POST) form(request) else emptyMap()
        if (path == "/oauth/token") return tokenEndpoint(form)
        return answer { if (path == "/oauth/revoke") revoke(form) else read(request) }
    }

    private suspend fun tokenEndpoint(form: Map<String, String>): HttpResponse {
        form["code"]?.let { code ->
            val grant = codes.getValue(code)
            return answer { exchange(grant, form) }.also { deliver(grant, it) }
        }
        val token = form.getValue("refresh_token")
        val used = refreshTokens.getValue(token)
        startRefresh(used)
        try {
            val response = answer { refresh(used, token, form) }
            deliver(used, response)
            if (response.status == 429) used.noRefreshBefore = clock.instant().plusSeconds(PAUSE_SECONDS)
            if (response === INVALID_GRANT) saidSessionEnded = true
            return response
        } finally {
            used.refreshesInFlight--
        }
    }

    private fun deliver(grant: Grant, response: HttpResponse) {
        if (response.status == 200) grant.delivered = grant.current
    }

    /** Sends the request over the network, where the next fault may meet it. */
    private suspend fun answer(handle: () -> HttpResponse): HttpResponse {
        val fault = faults.removeFirstOrNull()
        delay(ONE_WAY_MILLIS)
        when (fault) {
            Fault.REQUEST_LOST -> throw IOException("request lost")
            Fault.RATE_LIMITED -> return HttpResponse(429, mapOf("retry-after" to "$PAUSE_SECONDS"), ByteArray(0))
            Fault.UNAVAILABLE -> return HttpResponse(503, emptyMap(), ByteArray(0))
            Fault.RESPONSE_LOST, null -> Unit
        }
        val response = handle()
        delay(ONE_WAY_MILLIS)
        if (fault == Fault.RESPONSE_LOST) throw IOException("response lost")
        return response
    }

    private fun startRefresh(used: Grant) {
        refreshRequests++
        if (++used.refreshesInFlight > 1) violations += "two refresh requests at once"
        if (clock.instant() < used.noRefreshBefore) violations += "a refresh during the pause"
    }

    private fun exchange(grant: Grant, form: Map<String, String>): HttpResponse {
        refusal("authorization_code", form)?.let { return it }
        val valid =
            grant.alive && !grant.codeUsed &&
                form["redirect_uri"] == SignInAttempt.REDIRECT_URI && !form["code_verifier"].isNullOrEmpty()
        if (!valid) return INVALID_GRANT
        grant.codeUsed = true
        return tokenResponse(grant)
    }

    private fun refresh(grant: Grant, token: String, form: Map<String, String>): HttpResponse {
        refusal("refresh_token", form)?.let { return it }
        refreshErrorStatus?.let { return json(it, "") }
        if (!isStored(token)) violations += "$token used before it was stored"
        if (!grant.alive) return INVALID_GRANT
        val now = clock.instant()
        when {
            token == grant.current -> {
                grant.previous = grant.current
                grant.rotatedAt = now
            }
            token != grant.previous -> {
                violations += "$token was replaced more than one step back"
                grant.alive = false
            }
            else -> {
                if (grant.delivered == grant.current) violations += "$token used after its successor arrived"
                if (now > grant.rotatedAt.plus(RETRY_WINDOW)) grant.alive = false else retriesAccepted++
            }
        }
        // A retry also gets new tokens, which replace the unused successor.
        return if (grant.alive) tokenResponse(grant) else INVALID_GRANT
    }

    private fun refusal(grantType: String?, form: Map<String, String>): HttpResponse? =
        when {
            form["client_id"] != ENDPOINTS.clientId -> json(401, """{"error":"invalid_client"}""")
            form["grant_type"] != grantType -> json(400, """{"error":"unsupported_grant_type"}""")
            else -> null
        }

    private fun revoke(form: Map<String, String>): HttpResponse {
        refusal(null, form)?.let { return it }
        val token = form.getValue("token")
        revokedToken = token
        refreshTokens[token]?.alive = false
        return HttpResponse(200, emptyMap(), ByteArray(0))
    }

    private fun read(request: HttpRequest): HttpResponse {
        val token = request.headers.getValue("Authorization").removePrefix("Bearer ")
        if (!isStored(token)) violations += "$token used before it was stored"
        val valid = accessTokens[token]?.let { it.grant.alive && it.expiresAt > clock.instant() } == true
        return if (valid) json(200, "{}") else json(401, """{"error":"invalid_token"}""")
    }

    /** Returns the access token. The refresh token is the grant's current one. */
    private fun issueTokens(grant: Grant): String {
        grant.current = "refresh-${++issued}"
        refreshTokens[grant.current] = grant
        accessTokens["access-$issued"] = AccessToken(grant, clock.instant().plus(ACCESS_LIFETIME))
        return "access-$issued"
    }

    private fun tokenResponse(grant: Grant): HttpResponse =
        json(
            200,
            """{"access_token":"${issueTokens(grant)}","token_type":"Bearer",""" +
                """"expires_in":${ACCESS_LIFETIME.seconds},"refresh_token":"${grant.current}","scope":"mobile"}""",
        )

    companion object {
        const val ORIGIN = "https://host01.example.com"
        const val ONE_WAY_MILLIS = 1_000L

        /** The pause a rate limited client is asked for. */
        const val PAUSE_SECONDS = 7L
        val ACCESS_LIFETIME: Duration = Duration.ofSeconds(300)
        val RETRY_WINDOW: Duration = Duration.ofSeconds(60)

        private val INVALID_GRANT = json(400, """{"error":"invalid_grant","error_description":"ended"}""")

        private fun json(status: Int, text: String) = HttpResponse(status, emptyMap(), text.toByteArray())

        /** The fields of a form request. */
        fun form(request: HttpRequest): Map<String, String> =
            checkNotNull(request.body).decodeToString().split("&").associate {
                it.substringBefore("=") to URLDecoder.decode(it.substringAfter("="), "UTF-8")
            }
    }
}
