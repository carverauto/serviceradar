package com.serviceradar.mobile.core

import java.time.Clock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * The signed-in session on one installation.
 *
 * The app keeps one instance per saved installation, because two would refresh
 * against each other. [scope] must outlive every screen: refresh and sign-out run
 * in it, so a caller that goes away does not stop them for the others.
 */
class Session(
    private val api: ApiClient,
    private val oauth: OAuthClient,
    private val store: TokenStore,
    private val scope: CoroutineScope,
    private val clock: Clock = Clock.systemUTC(),
) {
    // The mutex guards the three fields below and every use of the store.
    private val mutex = Mutex()
    private var loaded = false
    private var tokens: Tokens? = null
    private var refreshing: Deferred<Result<Tokens>>? = null

    suspend fun isSignedIn(): Boolean = storedTokens() != null

    /**
     * Finishes [attempt] with the [callback] URL from the browser.
     *
     * @throws SignInException when the callback holds no code for this attempt.
     * @throws ApiException when the server gives no tokens for the code.
     */
    suspend fun signIn(attempt: SignInAttempt, callback: String) {
        val next = oauth.exchange(attempt.codeFrom(callback), attempt.codeVerifier)
        catching {
            mutex.withLock {
                store.save(next)
                replaceTokens(next)
            }
        }.getOrThrow()
    }

    /**
     * Reads [path] with a valid access token, refreshing it when needed.
     *
     * @throws ApiException.SessionEnded when the user must sign in again.
     */
    suspend fun get(path: ServerPath): ByteArray {
        val used = usableTokens()
        return try {
            api.get(path, used.accessToken)
        } catch (e: ApiException.Unexpected) {
            if (e.status != UNAUTHORIZED) throw e
            api.get(path, refreshed(used).accessToken)
        }
    }

    /**
     * Forgets the tokens, then asks the server to end the session. The server may be
     * out of reach; the tokens are gone from this phone either way.
     *
     * @throws ApiException.Unexpected when the store could not be cleared.
     */
    suspend fun signOut() {
        scope.async {
            catching {
                val (last, cleared) =
                    mutex.withLock {
                        val last = catching { load() }.getOrNull()
                        replaceTokens(null)
                        last to catching { store.clear() }
                    }
                if (last != null) catching { oauth.revoke(last.refreshToken ?: last.accessToken) }
                cleared.getOrThrow()
            }
        }.await().getOrThrow()
    }

    private suspend fun usableTokens(): Tokens {
        val current = storedTokens() ?: throw ApiException.SessionEnded()
        val refreshFrom = current.expiresAt.minusSeconds(REFRESH_MARGIN_SECONDS)
        // Without a refresh token only the server can say that the session is over.
        if (current.refreshToken == null || clock.instant() < refreshFrom) return current
        return try {
            refreshed(current)
        } catch (e: ApiException) {
            if (e is ApiException.SessionEnded || clock.instant() >= current.expiresAt) throw e
            // The refresh was early. The old token still works for a moment.
            current
        }
    }

    /** Returns tokens newer than [used]. All callers share one refresh request and its result. */
    private suspend fun refreshed(used: Tokens): Tokens {
        val refresh =
            mutex.withLock {
                val current = load() ?: throw ApiException.SessionEnded()
                if (current !== used) return current
                refreshing ?: scope.async { refresh(current) }.also { refreshing = it }
            }
        return refresh.await().getOrThrow()
    }

    private suspend fun refresh(from: Tokens): Result<Tokens> {
        val answer = catching { oauth.refresh(from.refreshToken ?: throw ApiException.SessionEnded()) }
        return mutex.withLock {
            // The user signed out or in again meanwhile. This answer is for the old session.
            if (tokens !== from) return@withLock Result.failure(ApiException.SessionEnded())
            refreshing = null
            answer.fold(
                onSuccess = { next ->
                    // Stored first: after a restart the server would soon refuse the old token.
                    catching {
                        store.save(next)
                        tokens = next
                        next
                    }
                },
                onFailure = { reason ->
                    if (reason is ApiException.SessionEnded) {
                        tokens = null
                        catching { store.clear() }
                    }
                    answer
                },
            )
        }
    }

    private suspend fun storedTokens(): Tokens? = catching { mutex.withLock { load() } }.getOrThrow()

    private suspend fun load(): Tokens? {
        if (!loaded) {
            tokens = store.load()
            loaded = true
        }
        return tokens
    }

    private fun replaceTokens(next: Tokens?) {
        loaded = true
        tokens = next
        refreshing = null
    }

    /** Catches every failure except the cancellation of the calling coroutine. */
    private suspend fun <T> catching(block: suspend () -> T): Result<T> =
        try {
            Result.success(block())
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            Result.failure(e as? ApiException ?: ApiException.Unexpected(null, e))
        }

    private companion object {
        const val UNAUTHORIZED = 401
        const val REFRESH_MARGIN_SECONDS = 60L
    }
}
