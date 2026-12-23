import Foundation
import WebRTC

/// Receives the live video of one camera. It sends nothing, and it never opens a camera, microphone or speaker.
///
/// `LiveVideoView` shows the video. `onEvent` is not called after `close`.
@MainActor
public final class LiveViewer {
    private static let factory = RTCPeerConnectionFactory(
        encoderFactory: nil, decoderFactory: RTCDefaultVideoDecoderFactory())
    /// Closing can take long, so it is not done on the main thread.
    private static let closing = DispatchQueue(label: "live-video-closing")

    private let onEvent: @MainActor (LiveEvent) -> Void
    private var connection: RTCPeerConnection?
    // WebRTC does not keep it.
    private var events: ConnectionEvents?
    private var track: RTCVideoTrack?
    private var renderers: [any RTCVideoRenderer] = []
    private var isOfferApplied = false
    private var waiting: [IceCandidate] = []
    private var known: Set<String> = []

    public init(iceServers: [IceServer], onEvent: @escaping @MainActor (LiveEvent) -> Void) {
        self.onEvent = onEvent
        let report: @Sendable (LiveEvent) -> Void = { [weak self] event in self?.report(event) }
        renderers = [FirstFrame { report(.firstFrame) }]
        let events = ConnectionEvents(report: report)
        self.events = events
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceServers = iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        connection = Self.factory.peerConnection(with: configuration, constraints: .empty, delegate: events)
    }

    /// Applies the server's offer and returns the answer to send back. Candidates of this phone arrive as events
    /// from then on, possibly before this returns.
    public func answer(offer: String) async throws -> String {
        try await applied {
            try open().setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer), completionHandler: $0)
        }
        try receiveOnlyVideo()
        isOfferApplied = true
        for candidate in waiting { use(candidate) }
        waiting = []
        let answer = try await createdAnswer()
        try await applied {
            try open().setLocalDescription(RTCSessionDescription(type: .answer, sdp: answer), completionHandler: $0)
        }
        return answer
    }

    /// Takes the server's candidates, also before the offer. Those it already had are ignored.
    public func addRemoteCandidates(_ candidates: [IceCandidate]) {
        for candidate in candidates where known.insert(candidate.candidate).inserted {
            if isOfferApplied { use(candidate) } else { waiting.append(candidate) }
        }
    }

    /// Ends the connection. A second call does nothing.
    public func close() {
        guard let connection else { return }
        for renderer in renderers { track?.remove(renderer) }
        renderers = []
        track = nil
        self.connection = nil
        events = nil
        let ended = HandedOver(value: connection)
        Self.closing.async { ended.value.close() }
    }

    func show(_ renderer: any RTCVideoRenderer) {
        guard connection != nil else { return }
        renderers.append(renderer)
        track?.add(renderer)
    }

    func hide(_ renderer: any RTCVideoRenderer) {
        renderers.removeAll { $0 === renderer }
        track?.remove(renderer)
    }

    /// WebRTC reports from threads of its own.
    private nonisolated func report(_ event: LiveEvent) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver(event) } }
    }

    private func deliver(_ event: LiveEvent) {
        if connection != nil { onEvent(event) }
    }

    private func open() throws -> RTCPeerConnection {
        guard let connection else { throw LiveViewerError(reason: "no connection") }
        return connection
    }

    private func receiveOnlyVideo() throws {
        for transceiver in try open().transceivers {
            if transceiver.mediaType == .video {
                track = transceiver.receiver.track as? RTCVideoTrack
            } else {
                // Playing sound would open the speaker, and the microphone with it.
                transceiver.setDirection(.inactive, error: nil)
            }
        }
        for renderer in renderers { track?.add(renderer) }
    }

    private func use(_ candidate: IceCandidate) {
        let native = RTCIceCandidate(
            sdp: candidate.candidate, sdpMLineIndex: Int32(candidate.sdpMLineIndex ?? 0), sdpMid: candidate.sdpMid)
        // One address that cannot be used is no reason to give up the others.
        connection?.add(native, completionHandler: { @Sendable _ in })
    }

    /// Waits for a step that WebRTC finishes on a thread of its own.
    private func applied(_ start: (@escaping @Sendable ((any Error)?) -> Void) throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (caller: CheckedContinuation<Void, any Error>) in
            do {
                try start { error in
                    if let error { caller.resume(throwing: refused(error)) } else { caller.resume() }
                }
            } catch {
                caller.resume(throwing: error)
            }
        }
    }

    private func createdAnswer() async throws -> String {
        let connection = try open()
        return try await withCheckedThrowingContinuation { (caller: CheckedContinuation<String, any Error>) in
            connection.answer(for: .empty) { @Sendable description, error in
                if let description {
                    caller.resume(returning: description.sdp)
                } else {
                    caller.resume(throwing: refused(error))
                }
            }
        }
    }
}

private func refused(_ error: (any Error)?) -> LiveViewerError {
    LiveViewerError(reason: error?.localizedDescription ?? "refused")
}

extension RTCMediaConstraints {
    fileprivate static var empty: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }
}

/// An object that its only owner gives to another thread.
private struct HandedOver<Value>: @unchecked Sendable {
    let value: Value
}

/// Calls `onArrival` once, for the first picture. WebRTC uses it from one thread at a time.
private final class FirstFrame: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let onArrival: @Sendable () -> Void
    private var hasArrived = false

    init(onArrival: @escaping @Sendable () -> Void) { self.onArrival = onArrival }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        if hasArrived || frame == nil { return }
        hasArrived = true
        onArrival()
    }
}
