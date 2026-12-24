package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport

/**
 * Sends nothing while the app is locked or off the screen.
 *
 * A request that only reads ends when the app leaves the screen, and is sent again when the lock is open. Any
 * other goes on: it is what the user has confirmed, or its answer holds new tokens, and a lost one signs the
 * user out.
 */
class LockedTransport(private val lock: AppLock, private val transport: HttpTransport) : HttpTransport {
    override suspend fun send(request: HttpRequest): HttpResponse {
        while (true) {
            lock.awaitOpen()
            if (!request.isRead) return transport.send(request)
            lock.whileOpen { transport.send(request) }?.let { return it }
        }
    }
}
