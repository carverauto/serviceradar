package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.TokenStore
import com.serviceradar.mobile.core.Tokens
import java.time.Instant
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/** Keeps the tokens of one installation in [document], which must be encrypted. */
class TokenDocument(private val document: Document) : TokenStore {
    override suspend fun load(): Tokens? = document.read()?.let { bytes ->
        readOrNull(bytes) { fields ->
            Tokens(
                accessToken = fields.getValue("access_token").jsonPrimitive.content,
                refreshToken = fields.getValue("refresh_token").jsonPrimitive.contentOrNull,
                expiresAt = Instant.parse(fields.getValue("expires_at").jsonPrimitive.content),
            )
        }
    }

    override suspend fun save(tokens: Tokens) {
        val fields = buildJsonObject {
            put("access_token", tokens.accessToken)
            put("refresh_token", tokens.refreshToken)
            put("expires_at", tokens.expiresAt.toString())
        }
        document.write(fields.toString().toByteArray())
    }

    override suspend fun clear() = document.delete()
}
