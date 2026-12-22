package com.serviceradar.mobile.map

import android.content.Context
import org.maplibre.android.MapLibre
import org.maplibre.android.offline.OfflineManager

/**
 * Deletes the pictures of background maps, which MapLibre keeps on this phone for all installations. They and their
 * addresses tell where an installation is. Call it on the main thread.
 */
fun deleteMapTiles(context: Context) {
    MapLibre.getInstance(context)
    OfflineManager.getInstance(context).clearAmbientCache(null)
}
