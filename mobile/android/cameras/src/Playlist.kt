package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.long
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.WebPath
import java.time.Instant

/** Where the player finds the video, and the time it starts with. It has no `toString`: the path holds a ticket. */
class Playlist private constructor(val path: WebPath, val from: Instant) {
    companion object {
        /** @throws ApiException.Unexpected when [body] has no playlist of the installation. */
        fun decode(body: ByteArray): Playlist {
            val data = data(body)
            val path = data.string("playlist_path")?.let(WebPath::parse) ?: throw ApiException.Unexpected(null)
            val from = data.long("from_us") ?: throw ApiException.Unexpected(null)
            return Playlist(path, instantOfMicros(from))
        }
    }
}
