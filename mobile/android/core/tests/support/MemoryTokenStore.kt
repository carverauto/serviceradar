package com.serviceradar.mobile.core

import java.io.IOException

/** Keeps tokens in memory and remembers every pair it was given. */
class MemoryTokenStore(initial: Tokens? = null) : TokenStore {
    var tokens: Tokens? = initial
        private set
    var failing = false

    /** Tokens cannot be read, as while the phone is locked, but they can be deleted. */
    var unreadable = false

    /** True once a call failed. */
    var hasFailed = false
        private set

    private val everSaved = mutableSetOf<String?>(initial?.accessToken, initial?.refreshToken)

    fun hasSeen(token: String): Boolean = token in everSaved

    override suspend fun load(): Tokens? {
        failIfBroken()
        if (unreadable) throw IOException("storage is locked")
        return tokens
    }

    override suspend fun save(tokens: Tokens) {
        failIfBroken()
        everSaved += tokens.accessToken
        everSaved += tokens.refreshToken
        this.tokens = tokens
    }

    override suspend fun clear() {
        failIfBroken()
        tokens = null
    }

    private fun failIfBroken() {
        if (!failing) return
        hasFailed = true
        throw IOException("storage is broken")
    }
}
