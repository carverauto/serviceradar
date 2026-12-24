package com.serviceradar.mobile.map

import java.io.IOException
import java.net.SocketException
import kotlinx.coroutines.flow.StateFlow
import okhttp3.Call
import okhttp3.Dispatcher
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody

/**
 * The network client of all maps, which asks servers only while [lock] is [open]. At any other time a request ends
 * as if there was no connection: MapLibre tries again later after that, and after no other failure of this kind.
 */
class MapRequests<T>(private val lock: StateFlow<T>, private val open: T) {
    private val client = OkHttpClient.Builder()
        // As many as MapLibre has under way at once.
        .dispatcher(Dispatcher().apply { maxRequestsPerHost = 20 })
        .addInterceptor(::send)
        .build()

    val calls: Call.Factory get() = client

    /** Ends what is under way each time [lock] is no longer [open]. Has to run as long as there can be maps. */
    suspend fun endWhenClosed(): Nothing = lock.collect { if (it != open) client.dispatcher.cancelAll() }

    private fun send(chain: Interceptor.Chain): Response {
        if (lock.value != open) throw SocketException("the app is locked")
        try {
            val response = chain.proceed(chain.request())
            // MapLibre would read it after this, where the failure of a cancelled request could not be changed.
            val body = response.body ?: return response
            return response.newBuilder().body(body.bytes().toResponseBody(body.contentType())).build()
        } catch (e: IOException) {
            throw if (chain.call().isCanceled()) SocketException("given up").apply { initCause(e) } else e
        }
    }
}
