package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.InstallationAddress
import java.time.Duration
import java.time.Instant

/** A timeline has parts in order within the day, whatever times it holds. A playlist is on the installation. */
object TimelineFuzz {
    private val START = Instant.parse("2026-06-12T00:00:00Z")
    private val END = START + Duration.ofDays(1)
    private val ADDRESS = InstallationAddress.parse("host01.example.com")

    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        decode {
            val day = RecordedDay.decode(data, START, END)
            var last = START
            for (part in day.parts) {
                check(part.from >= last && part.from < part.to && part.to <= END) { "$part after $last" }
                last = part.to
                val window = checkNotNull(day.window(part.from))
                check(window.to > part.from && window.to <= part.to) { "$window in $part" }
            }
        }
        decode { check(Playlist.decode(data).path.on(ADDRESS).startsWith("https://host01.example.com/")) }
    }

    private fun decode(read: () -> Unit) = try {
        read()
    } catch (_: ApiException.Unexpected) {
        // Another document.
    }
}
