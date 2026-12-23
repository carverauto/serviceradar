package com.serviceradar.mobile.explore.state

/** What the app asks before it resolves an alert whose device does not answer, or is not known to. */
data class ResolveQuestion(val alertId: String, val alertTitle: String, val title: String, val message: String) {
    val yes: String get() = YES
    val no: String get() = NO

    companion object {
        const val YES = "Resolve anyway"
        const val NO = "Keep it open"

        /** Null when the [device] is online. It is null itself when the app does not know it. */
        fun of(id: String, title: String, device: StateDevice?, offline: Int?): ResolveQuestion? = when {
            device?.isOnline == true -> null

            device?.isOffline == true -> ofOffline(id, title, device, offline)

            else -> ResolveQuestion(
                id,
                title,
                "Resolve this alert?",
                "The app does not know whether its device is online. Resolving closes the alert for everybody. " +
                    "It does not change the device.",
            )
        }

        /** [offline] is the number of devices at its site. */
        private fun ofOffline(id: String, title: String, device: StateDevice, offline: Int?): ResolveQuestion {
            val site = device.site
            val start = if (offline != null && offline > 1 && site != null) {
                "${numberOf(offline)} devices at $site still do not answer."
            } else {
                "${device.name} still does not answer."
            }
            return ResolveQuestion(
                id,
                title,
                "Resolve while ${device.name} is offline?",
                "$start Resolving closes the alert for everybody. It does not change the devices.",
            )
        }
    }
}
