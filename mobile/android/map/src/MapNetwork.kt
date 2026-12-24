package com.serviceradar.mobile.map

import android.content.Context
import org.maplibre.android.MapLibre
import org.maplibre.android.module.http.HttpRequestUtil

private var mapRequests: MapRequests<*>? = null

/**
 * From now on maps ask servers through [requests]. MapLibre has a network client of its own, so nothing else in the
 * app sees these requests. Call it on the main thread, before the first map.
 */
fun routeMapRequests(requests: MapRequests<*>) {
    mapRequests = requests
}

/** MapLibre must have started before it takes another client. */
internal fun startMapLibre(context: Context) {
    MapLibre.getInstance(context)
    mapRequests?.let { HttpRequestUtil.setOkHttpClient(it.calls) }
}
