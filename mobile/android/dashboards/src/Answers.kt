package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Reads the answers of one installation on [decoding], because a large one would stop the screen on
 * the main thread. Calls [onSessionEnded] before it throws [ApiException.SessionEnded].
 */
class Answers(
    private val decoding: CoroutineDispatcher = Dispatchers.Default,
    private val onSessionEnded: () -> Unit = {},
) {
    suspend fun <A, T> read(decode: (A) -> T, request: suspend () -> A): T {
        val answer =
            try {
                request()
            } catch (e: ApiException.SessionEnded) {
                onSessionEnded()
                throw e
            }
        return withContext(decoding) { decode(answer) }
    }
}
