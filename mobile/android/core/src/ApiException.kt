package com.serviceradar.mobile.core

import java.io.IOException

/** Why a request to the installation failed. */
sealed class ApiException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    /** The installation could not be reached, or its answer was lost. */
    class Offline(cause: IOException) : ApiException("offline", cause)

    /** The server is overloaded or down. It may say how long to wait. */
    class ServerUnavailable(val retryAfterSeconds: Long?) : ApiException("server unavailable")

    /** The server ended the session, or the user signed out. The user must sign in again. */
    class SessionEnded : ApiException("session ended")

    class Forbidden : ApiException("forbidden")

    class NotFound : ApiException("not found")

    /** Anything else. [status] is null when the failure is not an HTTP answer. */
    class Unexpected(val status: Int?, cause: Throwable? = null) :
        ApiException("unexpected answer: $status", cause)
}
