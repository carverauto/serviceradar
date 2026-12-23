package com.serviceradar.mobile.core

import java.net.URI

/** Bytes are refused as a whole, or every address they lead to is on the installation. */
object DiscoveryFuzz {
    private val installation = InstallationAddress.parse("host01.example.com:8443")

    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        val oauth =
            try {
                Discovery.decode(data).oauth
            } catch (_: IncompatibleInstallationException) {
                return
            }
        for (path in listOf(oauth.authorizationPath, oauth.tokenPath, oauth.revocationPath)) {
            val uri = URI(path.on(installation))
            check(uri.scheme == "https" && uri.rawAuthority == "host01.example.com:8443") { uri }
            check(uri.rawQuery == null && uri.rawFragment == null) { uri }
        }
    }
}
