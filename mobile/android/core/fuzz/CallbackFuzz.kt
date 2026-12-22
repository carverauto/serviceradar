package com.serviceradar.mobile.core

import com.code_intelligence.jazzer.api.FuzzedDataProvider
import java.net.URLEncoder

/** A callback gives a code only to the attempt whose state it carries. */
object CallbackFuzz {
    private val attempt = SignInAttempt("state-1", "verifier-1".padEnd(43, 'x'))
    private val otherAttempt = SignInAttempt("state-2", "verifier-2".padEnd(43, 'x'))

    @JvmStatic
    fun fuzzerTestOneInput(data: FuzzedDataProvider) {
        val callback = data.consumeRemainingAsString()
        val code = codeOrNull(attempt, callback) ?: return
        check(code.isNotEmpty())
        check(codeOrNull(otherAttempt, callback) == null) { "accepted for two states: $callback" }

        val rebuilt = "${SignInAttempt.REDIRECT_URI}?state=state-1&code=${URLEncoder.encode(code, "UTF-8")}"
        check(codeOrNull(attempt, rebuilt) == code) { "code changed: $callback" }
    }

    private fun codeOrNull(attempt: SignInAttempt, callback: String): String? =
        try {
            attempt.codeFrom(callback)
        } catch (_: SignInException) {
            null
        }
}
