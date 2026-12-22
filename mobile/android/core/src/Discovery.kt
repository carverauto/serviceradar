package com.serviceradar.mobile.core

import kotlinx.serialization.json.JsonObject

/** The app cannot work with this host. */
class IncompatibleInstallationException(val problem: Problem) : Exception(problem.name) {
    enum class Problem { NOT_SERVICERADAR, APP_TOO_OLD, SERVER_TOO_OLD }
}

/** The API levels this app can talk to. */
internal object ApiLevel {
    private val SUPPORTED = 1..1

    /** @throws IncompatibleInstallationException when [level] is outside the supported range. */
    fun check(level: Int) {
        if (level > SUPPORTED.last) {
            throw IncompatibleInstallationException(IncompatibleInstallationException.Problem.APP_TOO_OLD)
        }
        if (level < SUPPORTED.first) {
            throw IncompatibleInstallationException(IncompatibleInstallationException.Problem.SERVER_TOO_OLD)
        }
    }
}

enum class SignInStatus {
    AVAILABLE,

    /** An authenticating proxy in front of the installation blocks API calls. */
    PASSIVE_PROXY,

    /** Unavailable for a reason this app does not know. */
    UNAVAILABLE,
}

class OAuthEndpoints(
    val clientId: String,
    val scope: String,
    val authorizationPath: ServerPath,
    val tokenPath: ServerPath,
    val revocationPath: ServerPath,
)

/** The document at [PATH], which tells the app that a host is ServiceRadar and how to sign in. */
class Discovery private constructor(
    val apiLevel: Int,
    val signIn: SignInStatus,
    val oauth: OAuthEndpoints,
) {
    companion object {
        val PATH: ServerPath = checkNotNull(ServerPath.parse("/.well-known/serviceradar/mobile"))

        /** @throws IncompatibleInstallationException when the app cannot work with this document. */
        fun decode(body: ByteArray): Discovery {
            val document = parseObject(body)
            if (document?.string("product") != "serviceradar") refuse()
            val apiLevel = document.int("api_level") ?: refuse()
            // Checked before the other fields: another level may have another shape.
            ApiLevel.check(apiLevel)
            return Discovery(
                apiLevel,
                signInStatus(document["sign_in"] as? JsonObject ?: refuse()),
                endpoints(document["oauth"] as? JsonObject ?: refuse()),
            )
        }

        private fun signInStatus(signIn: JsonObject): SignInStatus =
            when {
                signIn.boolean("available") ?: refuse() -> SignInStatus.AVAILABLE
                signIn.string("reason") == "passive_proxy" -> SignInStatus.PASSIVE_PROXY
                else -> SignInStatus.UNAVAILABLE
            }

        private fun endpoints(oauth: JsonObject): OAuthEndpoints {
            // The phone hands only this address to the app. Any other would send the code elsewhere.
            if (oauth.string("redirect_uri") != SignInAttempt.REDIRECT_URI) refuse()
            return OAuthEndpoints(
                clientId = oauth.text("client_id"),
                scope = oauth.text("scope"),
                authorizationPath = oauth.path("authorization_path"),
                tokenPath = oauth.path("token_path"),
                revocationPath = oauth.path("revocation_path"),
            )
        }

        private fun JsonObject.text(name: String): String =
            string(name)?.takeIf { it.isNotEmpty() } ?: refuse()

        private fun JsonObject.path(name: String): ServerPath =
            string(name)?.let(ServerPath::parse) ?: refuse()

        private fun refuse(): Nothing =
            throw IncompatibleInstallationException(IncompatibleInstallationException.Problem.NOT_SERVICERADAR)
    }
}
