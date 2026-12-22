package com.serviceradar.mobile.core

import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.Random
import java.util.UUID

/** Why the browser's answer did not lead to a sign-in. */
sealed class SignInException(message: String) : Exception(message) {
    /** The URL is not a sign-in answer for this app. */
    class MalformedCallback : SignInException("malformed callback")

    /** The answer belongs to another sign-in, or another app made it up. */
    class StateMismatch : SignInException("state mismatch")

    /** The server refused. [error] is an OAuth code, such as "access_denied" when the user said no. */
    class Refused(val error: String, val description: String?) : SignInException("refused: $error")
}

/**
 * One trip through the system browser, protected by PKCE (RFC 7636) and a state value.
 *
 * Android may stop the app while the browser is open. The app keeps both values
 * in private storage until the callback arrives and then builds the attempt again.
 */
class SignInAttempt(val state: String, val codeVerifier: String) {
    /** The page to open in the system browser. */
    fun authorizationUrl(
        address: InstallationAddress,
        oauth: OAuthEndpoints,
        installationId: UUID,
        deviceName: String,
    ): String {
        val query =
            listOf(
                "response_type" to "code",
                "client_id" to oauth.clientId,
                "redirect_uri" to REDIRECT_URI,
                "scope" to oauth.scope,
                "state" to state,
                "code_challenge" to codeChallenge(),
                "code_challenge_method" to "S256",
                "installation_id" to installationId.toString(),
                "device_name" to acceptedDeviceName(deviceName),
            )
        return oauth.authorizationPath.on(address) +
            query.joinToString("&", prefix = "?") { (name, value) -> "$name=${percentEncode(value)}" }
    }

    /**
     * Returns the authorization code in the [callback] URL.
     *
     * @throws SignInException when the callback is malformed, belongs to another attempt, or reports a refusal.
     */
    fun codeFrom(callback: String): String {
        val start = "$REDIRECT_URI?"
        if (!callback.startsWith(start) || '#' in callback) throw SignInException.MalformedCallback()
        val fields = decodeQuery(callback.removePrefix(start))

        val received = fields["state"].orEmpty()
        if (!MessageDigest.isEqual(received.toByteArray(), state.toByteArray())) {
            throw SignInException.StateMismatch()
        }
        val code = fields["code"]
        val error = fields["error"]
        if (error.isNullOrEmpty() == code.isNullOrEmpty()) throw SignInException.MalformedCallback()
        if (!error.isNullOrEmpty()) throw SignInException.Refused(error, fields["error_description"])
        return checkNotNull(code)
    }

    private fun codeChallenge(): String =
        base64Url(MessageDigest.getInstance("SHA-256").digest(codeVerifier.toByteArray()))

    companion object {
        const val REDIRECT_URI = "com.serviceradar.mobile:/oauth/callback"

        private const val SECRET_BYTES = 32
        private const val MAX_DEVICE_NAME = 120

        /** Pass another [random] only in tests. */
        fun start(random: Random = SecureRandom()): SignInAttempt =
            SignInAttempt(state = secret(random), codeVerifier = secret(random))

        private fun secret(random: Random): String =
            base64Url(ByteArray(SECRET_BYTES).also(random::nextBytes))

        private fun base64Url(bytes: ByteArray): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

        private fun percentEncode(text: String): String = formEncode(text).replace("+", "%20")

        /** Every parameter may appear once. A second one could hide what was checked. */
        private fun decodeQuery(query: String): Map<String, String> {
            val fields = mutableMapOf<String, String>()
            for (part in query.split('&')) {
                val name = decode(part.substringBefore('='))
                if (fields.put(name, decode(part.substringAfter('=', ""))) != null) {
                    throw SignInException.MalformedCallback()
                }
            }
            return fields
        }

        private fun decode(text: String): String =
            try {
                URLDecoder.decode(text, "UTF-8")
            } catch (_: IllegalArgumentException) {
                throw SignInException.MalformedCallback()
            }

        /** The server takes 1 to 120 printable characters. Users can name a phone anything. */
        private fun acceptedDeviceName(name: String): String =
            name.filterNot { it.isISOControl() || it == '\uFFFE' || it == '\uFFFF' }
                .trim()
                .take(MAX_DEVICE_NAME)
                // The cut may have split a character that takes two units.
                .trimEnd { it.isWhitespace() || it.isHighSurrogate() }
                .ifEmpty { "Android device" }
    }
}
