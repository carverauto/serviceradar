package com.serviceradar.mobile.core

import java.time.Instant

/** The credentials of one session. It has no `toString` on purpose, so logs cannot show them. */
class Tokens(
    val accessToken: String,
    /** Null when the server allows no refresh. */
    val refreshToken: String?,
    val expiresAt: Instant,
) {
    companion object {
        /** Decodes a token response. Returns null when it is not one. */
        fun decode(body: ByteArray, requestedAt: Instant): Tokens? {
            val fields = parseObject(body) ?: return null
            if (!fields.string("token_type").equals("Bearer", ignoreCase = true)) return null
            val accessToken = fields.string("access_token")?.takeIf(::fitsInHeader) ?: return null
            val lifetime = fields.int("expires_in")?.takeIf { it > 0 } ?: return null
            val refreshToken = fields.string("refresh_token")?.takeIf { it.isNotEmpty() }
            return Tokens(accessToken, refreshToken, requestedAt.plusSeconds(lifetime.toLong()))
        }

        private fun fitsInHeader(token: String) = token.isNotEmpty() && token.all { it in '!'..'~' }
    }
}

/**
 * Keeps the tokens of one installation. The app implements it with Keystore-backed
 * storage that is excluded from backups.
 */
interface TokenStore {
    /**
     * Returns null also when the stored tokens can never be read again, for example
     * because the Keystore lost their key. Throws only when a later try may work.
     */
    suspend fun load(): Tokens?

    /** Returns only when the tokens would survive a restart of the app. */
    suspend fun save(tokens: Tokens)

    suspend fun clear()
}
