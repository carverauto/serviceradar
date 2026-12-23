package com.serviceradar.mobile.core

import java.time.Instant

/** Token and bootstrap replies decode or are refused, and no token can break out of its header. */
object ReplyFuzz {
    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        Tokens.decode(data, Instant.EPOCH)?.let { tokens ->
            check(tokens.accessToken.isNotEmpty() && tokens.accessToken.all { it in '!'..'~' })
            check(tokens.expiresAt > Instant.EPOCH)
        }
        try {
            Bootstrap.decode(data)
        } catch (_: ApiException.Unexpected) {
            // Not a bootstrap document.
        } catch (_: IncompatibleInstallationException) {
            // Another API level.
        }
    }
}
