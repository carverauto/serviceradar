package com.serviceradar.mobile.core

import java.io.IOException

/** Keeps tokens in memory and remembers every pair it was given. */
class MemoryTokenStore(initial: Tokens? = null) : TokenStore {
    var tokens: Tokens? = initial
        private set
    var failing = false

    private val everSaved = mutableSetOf<String?>(initial?.accessToken, initial?.refreshToken)

    fun hasSeen(token: String): Boolean = token in everSaved

    override suspend fun load(): Tokens? = tokens

    override suspend fun save(tokens: Tokens) {
        if (failing) throw IOException("storage is broken")
        everSaved += tokens.accessToken
        everSaved += tokens.refreshToken
        this.tokens = tokens
    }

    override suspend fun clear() {
        if (failing) throw IOException("storage is broken")
        tokens = null
    }
}
