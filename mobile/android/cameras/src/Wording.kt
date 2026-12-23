package com.serviceradar.mobile.cameras

// The iOS app says the same.

internal object LiveText {
    const val OFF = "Live view is turned off on this installation."
    const val BUDGET_USED =
        "You are already watching as many live cameras as you are allowed. Close one to open another."
    const val AGENT_OFFLINE = "The agent of this camera is offline."
    const val NO_ANSWER = "The camera did not answer in time."
    const val LOST = "The connection was lost."
    const val NOT_OPENED = "The camera could not be opened."
}

internal object StillText {
    const val NO_PERMISSION = "No picture. Your account has no permission for live view."
    private const val NONE = "No picture. The camera did not give one."

    fun takenAt(time: String) = "Picture from $time"

    /** The [reason] is a code of the server. */
    fun of(reason: String?): String = when (reason) {
        "pending" -> "No picture yet. The camera was asked for one."
        "agent_offline" -> "No picture. The agent of this camera is offline."
        "agent_upgrade_required" -> "No picture. The agent of this camera needs an update."
        "authentication_failed" -> "No picture. The camera refused the sign-in of its agent."
        "camera_missing" -> "No picture. The camera is no longer found."
        "snapshot_unsupported" -> "No picture. This camera has no stills."
        else -> NONE
    }
}

object RecordingText {
    const val NOT_PLAYED = "The recording could not be played."
    const val NOTHING_RECORDED = "Nothing was recorded on this day."
}

const val TRY_AGAIN = "Try again"
