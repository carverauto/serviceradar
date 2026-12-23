package com.serviceradar.mobile.map

import android.content.Context
import java.io.IOException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import org.maplibre.android.MapLibre
import org.maplibre.android.offline.OfflineManager

/**
 * Deletes the pictures of background maps, which MapLibre keeps on this phone for all installations. They and their
 * addresses tell where an installation is. Call it on the main thread. Returns once they are gone, and throws when
 * MapLibre could not delete them.
 */
suspend fun deleteMapTiles(context: Context) {
    MapLibre.getInstance(context)
    suspendCancellableCoroutine { done ->
        OfflineManager.getInstance(context).clearAmbientCache(
            object : OfflineManager.FileSourceCallback {
                override fun onSuccess() {
                    if (done.isActive) done.resume(Unit)
                }

                override fun onError(message: String) {
                    if (done.isActive) done.resumeWithException(IOException(message))
                }
            },
        )
    }
}
