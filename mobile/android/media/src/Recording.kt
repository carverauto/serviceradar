package com.serviceradar.mobile.media

enum class RecordingState {
    /** Waits for video. It goes on by itself. */
    LOADING,
    PLAYING,
    PAUSED,

    /** At the end, and no next playlist was there in time. */
    ENDED,
}

enum class RecordingFailure {
    /** The installation refuses the ticket in the playlist's address (HTTP 403). */
    REFUSED,

    /** The installation did not answer, or cannot at the moment. */
    UNREACHABLE,

    /** The recording is missing or damaged, or this phone cannot play it. */
    UNPLAYABLE,
}

sealed interface RecordingEvent {
    data class State(val state: RecordingState) : RecordingEvent

    /** The prepared playlist is now the current one, and positions count from its start. */
    data object NextStarted : RecordingEvent

    /** Playing stopped. The position stays, so a new playlist can go on from there. */
    data class Failed(val reason: RecordingFailure) : RecordingEvent
}
