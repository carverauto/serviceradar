package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.SignInAttempt
import java.io.IOException
import java.net.URI
import java.net.URLDecoder
import kotlinx.coroutines.delay

/** An installation with one user, whose email address names the host. */
class FakeInstallation(val host: String) {
    var discovery = discovery()
    var isReachable = true
    var apiStatus = 200
    var retryAfterSeconds: Int? = null
    var features = """{"id":"dashboards","available":true,"reason":null}"""
    var homeDashboard = "null"
    var permissions = emptyList<String>()

    /** How long an access token works. The app can get a new one for it. */
    var tokenSeconds = 86_400

    /** Answers the requests below "/api/mobile/v1/dashboards". */
    var dashboards: (path: String, request: HttpRequest) -> HttpResponse = { _, _ -> json(404, "{}") }

    /** Answers queries, and requests below "/api/mobile/v1/alerts". */
    var explore: (path: String, request: HttpRequest) -> HttpResponse = { _, _ -> json(404, "{}") }

    /** Requests that this host should never get, such as a token of another one. */
    val violations = mutableListOf<String>()
    val paths = mutableListOf<String>()

    private var issued = 0
    private val codes = mutableMapOf<String, String>()
    private val live = mutableSetOf<String>()

    /** The access tokens that still work. */
    val sessions: Int
        get() = live.size

    /** The user approves on [page]. Returns the callback URL. */
    fun approve(page: String): String {
        val query = fields(URI(page).rawQuery)
        val code = "code-${++issued}-$host"
        codes[code] = query.getValue("state")
        return "${SignInAttempt.REDIRECT_URI}?code=$code&state=${query["state"]}"
    }

    /** An administrator removes the phone. */
    fun endSessions() = live.clear()

    fun answer(request: HttpRequest): HttpResponse {
        val path = request.url.removePrefix("https://$host")
        paths += path
        return when (path) {
            "/.well-known/serviceradar/mobile" -> json(200, discovery)

            "/oauth/token" -> exchange(fields(checkNotNull(request.body).decodeToString()))

            "/oauth/revoke" -> revoke(fields(checkNotNull(request.body).decodeToString()))

            "/api/mobile/v1/bootstrap" -> bootstrap(request)

            else -> when {
                path.startsWith(DASHBOARDS) -> dashboard(request, path)
                path == "/api/query" || path.startsWith(ALERTS) -> refusal(request) ?: explore(path, request)
                else -> json(404, "{}")
            }
        }
    }

    private fun exchange(form: Map<String, String>): HttpResponse {
        val isKnown = codes.remove(form["code"]) != null || live.remove(form["refresh_token"])
        if (!isKnown) return json(400, """{"error":"invalid_grant"}""")
        val token = "token-${++issued}-$host"
        live += token
        val tokens = """"access_token":"$token","refresh_token":"$token","expires_in":$tokenSeconds"""
        return json(200, """{$tokens,"token_type":"Bearer"}""")
    }

    private fun revoke(form: Map<String, String>): HttpResponse {
        val token = form.getValue("token")
        if (!token.endsWith("-$host")) violations += "$token sent to $host"
        live -= token
        return json(200, "{}")
    }

    private fun dashboard(request: HttpRequest, path: String): HttpResponse =
        refusal(request) ?: dashboards(path.removePrefix(DASHBOARDS), request)

    private fun refusal(request: HttpRequest): HttpResponse? {
        val token = request.headers.getValue("Authorization").removePrefix("Bearer ")
        if (!token.endsWith("-$host")) violations += "$token sent to $host"
        return if (token in live) null else json(401, """{"error":"invalid_token"}""")
    }

    private fun bootstrap(request: HttpRequest): HttpResponse {
        refusal(request)?.let { return it }
        return json(
            apiStatus,
            """{"api_level":1,"user":{"email":"operator@$host","display_name":null},
               "permissions":[${permissions.joinToString { "\"$it\"" }}],
               "features":[$features],"home_dashboard":$homeDashboard}""",
        )
    }

    fun json(status: Int, text: String): HttpResponse {
        val headers = retryAfterSeconds?.let { mapOf("Retry-After" to "$it") }.orEmpty()
        return HttpResponse(status, headers, text.toByteArray())
    }

    private fun fields(encoded: String): Map<String, String> = encoded.split("&").associate {
        it.substringBefore("=") to URLDecoder.decode(it.substringAfter("="), "UTF-8")
    }

    companion object {
        private const val ALERTS = "/api/mobile/v1/alerts/"
        private const val DASHBOARDS = "/api/mobile/v1/dashboards"

        fun discovery(apiLevel: Int = 1, available: Boolean = true, reason: String? = null): String {
            val quoted = reason?.let { "\"$it\"" }
            return """{"product":"serviceradar","api_level":$apiLevel,
                "sign_in":{"available":$available,"reason":$quoted},
                "oauth":{"client_id":"serviceradar-mobile","scope":"mobile",
                    "redirect_uri":"${SignInAttempt.REDIRECT_URI}","authorization_path":"/oauth/authorize",
                    "token_path":"/oauth/token","revocation_path":"/oauth/revoke"}}"""
        }
    }
}

/** Every request takes [ONE_WAY_MILLIS] there and back. */
class FakeInternet(vararg hosts: FakeInstallation) : HttpTransport {
    private val hosts = hosts.associateBy { it.host }

    override suspend fun send(request: HttpRequest): HttpResponse {
        val host = hosts[URI(request.url).host]
        delay(ONE_WAY_MILLIS)
        if (host?.isReachable != true) throw IOException("no route")
        return host.answer(request).also { delay(ONE_WAY_MILLIS) }
    }

    companion object {
        const val ONE_WAY_MILLIS = 1_000L
    }
}
