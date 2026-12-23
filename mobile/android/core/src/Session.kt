package com.serviceradar.mobile.core

import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlin.coroutines.ContinuationInterceptor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonObject

/**
 * The signed-in session on one installation.
 *
 * The app keeps one instance per saved installation, because two would refresh
 * against each other. [scope] must outlive every screen: sign-in, refresh and
 * sign-out run in it, so a caller that goes away does not stop them halfway.
 *
 * Every call throws [ApiException.StorageUnavailable] when the tokens it needs cannot
 * be read or stored. A later call tries again.
 */
class Session(
    private val api: ApiClient,
    private val oauth: OAuthClient,
    private val store: TokenStore,
    private val scope: CoroutineScope,
    private val clock: Clock = Clock.systemUTC(),
) {
    // The mutex guards the fields below and every use of the store.
    private val mutex = Mutex()
    private var loaded = false

    /** The pair in use. It is always stored. */
    private var tokens: Tokens? = null

    /** A pair the server issued that could not be stored yet. It replaces [tokens] once it is. */
    private var unsaved: Tokens? = null
    private var refreshing: Deferred<Result<Tokens>>? = null

    /**
     * The time in which the server asked for no further refresh. It has a start, so a clock
     * that is moved back does not make it longer.
     */
    private var pause: OpenEndRange<Instant>? = null

    /** Counts what the user did, so that a sign-in notices that a later action overtook it. */
    private var handovers = 0

    /** Counts the sessions that ended. A request never goes on with the tokens of a later sign-in. */
    private var ended = 0

    /** The [tokens] a request uses, and the session they belong to. */
    private class InUse(val tokens: Tokens, val session: Int)

    suspend fun isSignedIn(): Boolean = mutex.withLock { storedTokens() } != null

    /**
     * Finishes [attempt] with the [callback] URL from the browser. After
     * [ApiException.StorageUnavailable] the user is signed in, and the next call stores the tokens.
     *
     * @throws SignInException when the callback holds no code for this attempt.
     * @throws ApiException.SessionEnded when the server refuses the code, or the user
     *   signed out or in again meanwhile.
     * @throws ApiException when the server gives no tokens for the code.
     */
    suspend fun signIn(attempt: SignInAttempt, callback: String) {
        val code = attempt.codeFrom(callback)
        inScope {
            val handover = mutex.withLock { ++handovers }
            val next = oauth.exchange(code, attempt.codeVerifier)
            mutex.withLock {
                if (handover == handovers) {
                    // The server ended the old session when it gave out the code.
                    forget()
                    loaded = true
                    adopt(next)
                    return@inScope
                }
            }
            catching { revoke(next) }
            throw ApiException.SessionEnded()
        }
    }

    /**
     * Reads [path] with a valid access token, refreshing it when needed.
     *
     * @throws ApiException.SessionEnded when the user must sign in again.
     */
    suspend fun get(path: ServerPath, query: Map<String, String> = emptyMap()): ByteArray =
        authorized { token -> api.get(path, token, query) }

    /** Sends [body] to [path], with the same rules as [get]. */
    suspend fun post(path: ServerPath, body: JsonObject): ByteArray =
        authorized { token -> api.postJson(path, token, body) }

    /** Asks for a file as [ApiClient.postForFile] does, with the same rules as [get]. */
    suspend fun postForFile(path: ServerPath, body: JsonObject, type: String, maxResponseBytes: Int): HttpResponse =
        authorized { token -> api.postForFile(path, token, body, type, maxResponseBytes) }

    /** Returns every answer that [ApiClient.answer] does, with the same rules as [get]. */
    suspend fun answer(call: ApiCall): HttpResponse = authorized { token -> api.answer(call, token) }

    /**
     * Deletes the tokens, then asks the server to end the session. The server may be out of
     * reach, or the tokens unreadable; they are gone from this phone either way.
     *
     * @throws ApiException.StorageUnavailable when the stored tokens could not be deleted.
     *   The user can sign out again.
     */
    suspend fun signOut() = inScope {
        val (last, cleared) =
            mutex.withLock {
                handovers++
                val last = unsaved ?: catching { load() }.getOrNull()
                forget()
                last to catching { storage { store.clear() } }
            }
        if (last != null) catching { revoke(last) }
        cleared.getOrThrow()
    }

    /** Sends a request again after a 401, which says that the server did not act on it. */
    private suspend fun <T> authorized(send: suspend (accessToken: String) -> T): T {
        val used = usableTokens()
        return try {
            send(used.tokens.accessToken)
        } catch (e: ApiException.Unexpected) {
            if (e.status != UNAUTHORIZED) throw e
            send(refreshed(used).accessToken)
        }
    }

    private suspend fun usableTokens(): InUse {
        val used = mutex.withLock { InUse(storedTokens() ?: throw ApiException.SessionEnded(), ended) }
        val current = used.tokens
        val refreshFrom = current.expiresAt.minusSeconds(REFRESH_MARGIN_SECONDS)
        // Without a refresh token only the server can say that the session is over.
        if (current.refreshToken == null || clock.instant() < refreshFrom) return used
        return try {
            InUse(refreshed(used), used.session)
        } catch (e: ApiException) {
            if (e is ApiException.SessionEnded || clock.instant() >= current.expiresAt) throw e
            // The refresh was early. The old token still works for a moment.
            used
        }
    }

    /** Returns tokens newer than [used]. All callers share one refresh request and its result. */
    private suspend fun refreshed(used: InUse): Tokens {
        val refresh =
            mutex.withLock {
                if (used.session != ended) throw ApiException.SessionEnded()
                saveUnsaved()
                val current = load() ?: throw ApiException.SessionEnded()
                if (current !== used.tokens) return current
                refreshing ?: startRefresh(current)
            }
        return refresh.await().getOrThrow()
    }

    /** The caller's context goes with the request, because the transport can treat some callers in another way. */
    private suspend fun startRefresh(from: Tokens): Deferred<Result<Tokens>> {
        val now = clock.instant()
        pause?.takeIf { now in it }?.let {
            // Rounded up, so that a caller who waits this long is not early.
            val left = Duration.between(now, it.endExclusive)
            throw ApiException.ServerUnavailable(left.plusNanos(NANOS_ROUND_UP).seconds)
        }
        val context = currentCoroutineContext().minusKey(Job).minusKey(ContinuationInterceptor)
        return scope.async(context) { refresh(from) }.also { refreshing = it }
    }

    private suspend fun refresh(from: Tokens): Result<Tokens> {
        val answer = catching { oauth.refresh(from.refreshToken ?: throw ApiException.SessionEnded()) }
        return mutex.withLock {
            // The user signed out or in again meanwhile. This answer is for the old session.
            if (tokens !== from) return@withLock Result.failure(ApiException.SessionEnded())
            refreshing = null
            answer.fold(
                onSuccess = { next -> catching { adopt(next) } },
                onFailure = { reason ->
                    if (reason is ApiException.SessionEnded) {
                        forget()
                        catching { store.clear() }
                    }
                    if (reason is ApiException.ServerUnavailable) {
                        val start = clock.instant()
                        pause = reason.retryAfterSeconds?.let { start..<start.plusSeconds(it) }
                    }
                    answer
                },
            )
        }
    }

    private suspend fun revoke(last: Tokens) = oauth.revoke(last.refreshToken ?: last.accessToken)

    private suspend fun storedTokens(): Tokens? {
        try {
            saveUnsaved()
        } catch (e: ApiException.StorageUnavailable) {
            // The access token of the pair before may still work.
            if (tokens == null) throw e
        }
        return load()
    }

    private suspend fun load(): Tokens? {
        if (!loaded) {
            tokens = storage { store.load() }
            loaded = true
        }
        return tokens
    }

    private suspend fun saveUnsaved() {
        unsaved?.let { adopt(it) }
    }

    /**
     * Stores [next], then puts it to use: after a restart the server would soon refuse the
     * old refresh token. For the same reason a pair that cannot be stored is kept.
     */
    private suspend fun adopt(next: Tokens): Tokens {
        unsaved = next
        storage { store.save(next) }
        unsaved = null
        tokens = next
        return next
    }

    private fun forget() {
        ended++
        tokens = null
        unsaved = null
        refreshing = null
        pause = null
    }

    /** Runs [block] to its end, also when the caller goes away. */
    private suspend fun inScope(block: suspend () -> Unit) = scope.async { catching(block) }.await().getOrThrow()

    private suspend fun <T> storage(block: suspend () -> T): T = try {
        block()
    } catch (e: Exception) {
        currentCoroutineContext().ensureActive()
        throw ApiException.StorageUnavailable(e)
    }

    /** Catches every failure except the cancellation of the calling coroutine. */
    private suspend fun <T> catching(block: suspend () -> T): Result<T> = try {
        Result.success(block())
    } catch (e: Exception) {
        currentCoroutineContext().ensureActive()
        Result.failure(e as? ApiException ?: ApiException.Unexpected(null, e))
    }

    private companion object {
        const val UNAUTHORIZED = 401
        const val REFRESH_MARGIN_SECONDS = 60L
        const val NANOS_ROUND_UP = 999_999_999L
    }
}
