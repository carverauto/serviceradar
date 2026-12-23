package com.serviceradar.mobile.core

import com.code_intelligence.jazzer.api.FuzzedDataProvider

/** Any accepted input must be HTTPS and must parse back to itself. */
object InstallationAddressFuzz {
    @JvmStatic
    fun fuzzerTestOneInput(data: FuzzedDataProvider) {
        val address =
            try {
                InstallationAddress.parse(data.consumeRemainingAsString())
            } catch (_: InstallationAddress.ParseException) {
                return
            }
        check(address.origin.startsWith("https://"))
        check(InstallationAddress.parse(address.origin) == address)
    }
}
