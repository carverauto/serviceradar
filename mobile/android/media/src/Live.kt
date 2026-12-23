package com.serviceradar.mobile.media

/** A server that helps the phone and the installation to reach each other. It has no `toString`: it holds a password. */
class IceServer(val urls: List<String>, val username: String?, val credential: String?)

/** A network address of one side, in the fields the server's signalling uses. */
data class IceCandidate(val candidate: String, val sdpMid: String?, val sdpMLineIndex: Int?)

enum class LiveState {
    CONNECTING,
    CONNECTED,

    /** Nothing arrives at the moment. It becomes CONNECTED again by itself, or FAILED. */
    INTERRUPTED,

    /** Over. A new viewer is needed. */
    FAILED,
}

sealed interface LiveEvent {
    data class State(val state: LiveState) : LiveEvent

    /** An address of this phone, for the server. */
    data class LocalCandidate(val candidate: IceCandidate) : LiveEvent

    /** The first picture arrived and could be decoded. */
    data object FirstFrame : LiveEvent
}

/** The offer cannot be answered, or the viewer was closed meanwhile. */
class LiveViewerException(message: String) : Exception(message)
