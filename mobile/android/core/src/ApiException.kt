package com.serviceradar.mobile.core

import java.io.IOException

/** Why a request to the installation failed. */
sealed class ApiException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    /** The installation could not be reached, or its answer was lost. */
    class Offline(cause: IOException) : ApiException("offline", cause)

    /** The certificate is not trusted on this phone, or belongs to another host. */
    class UntrustedCertificate(cause: IOException) : ApiException("untrusted certificate", cause)

    /** The server is overloaded or down. It may say how long to wait, which is an hour at most. */
    class ServerUnavailable(val retryAfterSeconds: Long?) : ApiException("server unavailable")

    /** The server ended the session, or the user signed out. The user must sign in again. */
    class SessionEnded : ApiException("session ended")

    /** The phone could not read or change the stored tokens, for example while it is locked. */
    class StorageUnavailable(cause: Exception) : ApiException("storage unavailable", cause)

    /**
     * The server understood the call but not what it asks for, such as a query with a mistake.
     * [reason] is the server's text for the user, or a code such as "starrocks_required".
     */
    class Rejected(val reason: String?) : ApiException("rejected")

    class Forbidden : ApiException("forbidden")

    class NotFound : ApiException("not found")

    /** Anything else. [status] is null when the failure is not an HTTP answer. */
    class Unexpected(val status: Int?, cause: Throwable? = null) :
        ApiException("unexpected answer: $status", cause)
}
