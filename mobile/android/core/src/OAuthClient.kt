package com.serviceradar.mobile.core

import java.time.Clock

/** The token and revocation endpoints of one installation. */
class OAuthClient(
    private val api: ApiClient,
    private val endpoints: OAuthEndpoints,
    private val clock: Clock = Clock.systemUTC(),
) {
    /** @throws ApiException.SessionEnded when the code is no longer valid. */
    suspend fun exchange(code: String, codeVerifier: String): Tokens = requestTokens(
        mapOf(
            "grant_type" to "authorization_code",
            "code" to code,
            "redirect_uri" to SignInAttempt.REDIRECT_URI,
            "client_id" to endpoints.clientId,
            "code_verifier" to codeVerifier,
        ),
    )

    /**
     * The result keeps [refreshToken] when the server sends no new one (RFC 6749, section 6).
     *
     * @throws ApiException.SessionEnded when the server ended the session.
     */
    suspend fun refresh(refreshToken: String): Tokens {
        val next =
            requestTokens(
                mapOf(
                    "grant_type" to "refresh_token",
                    "refresh_token" to refreshToken,
                    "client_id" to endpoints.clientId,
                ),
            )
        return Tokens(next.accessToken, next.refreshToken ?: refreshToken, next.expiresAt)
    }

    /** Ends the session on the server. Any token of the session will do. */
    suspend fun revoke(token: String) {
        api.postForm(
            endpoints.revocationPath,
            mapOf("token" to token, "client_id" to endpoints.clientId),
        ).bodyIfOk()
    }

    private suspend fun requestTokens(fields: Map<String, String>): Tokens {
        // Taken before the request, so the tokens never look fresher than they are.
        val requestedAt = clock.instant()
        val response = api.postForm(endpoints.tokenPath, fields)
        if (response.status == BAD_REQUEST) {
            // The other codes are about a mistake of the app, and are no text for the user.
            val isEnded = parseObject(response.body)?.string("error") == "invalid_grant"
            throw if (isEnded) ApiException.SessionEnded() else ApiException.Unexpected(response.status)
        }
        return Tokens.decode(response.bodyIfOk(), requestedAt) ?: throw ApiException.Unexpected(response.status)
    }

    private companion object {
        const val BAD_REQUEST = 400
    }
}
