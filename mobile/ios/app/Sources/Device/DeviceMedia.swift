import AVFAudio
import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarMedia
import UIKit

/// WebRTC and the player of the system, for the app model.
@MainActor final class DeviceMedia {
    /// Hears when a live picture is over other apps. The model has the media, so this one is weak.
    weak var model: AppModel?

    init() {
        // Without this category the system offers no picture in picture. The app is silent, so the sound of
        // other apps goes on.
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
    }

    var cameraMedia: CameraMedia {
        CameraMedia(
            connect: { servers, onEvent in
                DeviceLiveConnection(servers, onEvent: onEvent) { self.pictureInPictureChanged(isActive: $0) }
            },
            play: { onEvent in DeviceRecordingPlayer(onEvent: onEvent) })
    }

    private func pictureInPictureChanged(isActive: Bool) {
        guard let model else { return }
        model.pictureInPictureChanged(isActive: isActive)
        // The user closed the small picture and does not come back to the app.
        if !isActive, UIApplication.shared.applicationState == .background { closeLiveCameras(of: model) }
    }
}

/// A live camera. A view shows its `viewer`.
final class DeviceLiveConnection: LiveConnection {
    let viewer: LiveViewer
    /// Nil on a device that has none.
    let pictureInPicture: LivePictureInPicture?
    private let onPictureInPicture: @MainActor (Bool) -> Void

    init(
        _ servers: [ServiceRadarCameras.IceServer],
        onEvent: @escaping @MainActor (ServiceRadarCameras.LiveEvent) -> Void,
        onPictureInPicture: @escaping @MainActor (Bool) -> Void
    ) {
        let servers = servers.map {
            ServiceRadarMedia.IceServer(urls: $0.urls, username: $0.username, credential: $0.credential)
        }
        let viewer = LiveViewer(iceServers: servers) { event in
            if let event = ServiceRadarCameras.LiveEvent(event) { onEvent(event) }
        }
        self.viewer = viewer
        self.onPictureInPicture = onPictureInPicture
        pictureInPicture =
            LivePictureInPicture.isSupported ? LivePictureInPicture(viewer: viewer, onChange: onPictureInPicture) : nil
    }

    func answer(offer: String) async throws -> String { try await viewer.answer(offer: offer) }

    func addRemoteCandidates(_ candidates: [ServiceRadarCameras.IceCandidate]) {
        viewer.addRemoteCandidates(
            candidates.map {
                ServiceRadarMedia.IceCandidate(
                    candidate: $0.candidate, sdpMid: $0.sdpMid, sdpMLineIndex: $0.sdpMLineIndex)
            })
    }

    func close() {
        viewer.close()
        guard let pictureInPicture, pictureInPicture.isActive else { return }
        pictureInPicture.stop()
        // It can be gone before the system says that the small picture is closed.
        onPictureInPicture(false)
    }
}

/// Plays recordings. A view shows its `video`.
final class DeviceRecordingPlayer: ServiceRadarCameras.RecordingPlayer {
    let video: ServiceRadarMedia.RecordingPlayer

    init(onEvent: @escaping @MainActor (PlayerEvent) -> Void) {
        video = ServiceRadarMedia.RecordingPlayer { onEvent(PlayerEvent($0)) }
    }

    var position: TimeInterval { video.position }

    func open(_ playlist: URL, at position: TimeInterval) { video.open(playlist, at: position) }
    func prepareNext(_ playlist: URL) { video.prepareNext(playlist) }
    func play() { video.play() }
    func pause() { video.pause() }
    func seek(to position: TimeInterval) { video.seek(to: position) }
    func close() { video.close() }
}

extension ServiceRadarCameras.LiveEvent {
    /// Nil for what can still end well.
    fileprivate init?(_ event: ServiceRadarMedia.LiveEvent) {
        switch event {
        case .state(.connected): self = .connected
        case .state(.failed): self = .failed
        case .state(.connecting), .state(.interrupted): return nil
        case .localCandidate(let own):
            self = .localCandidate(
                ServiceRadarCameras.IceCandidate(
                    candidate: own.candidate, sdpMid: own.sdpMid, sdpMLineIndex: own.sdpMLineIndex))
        case .firstFrame: self = .firstFrame
        }
    }
}

extension PlayerEvent {
    fileprivate init(_ event: RecordingEvent) {
        self =
            switch event {
            case .state(.loading): .loading
            case .state(.playing): .playing
            case .state(.paused): .paused
            case .state(.ended): .ended
            case .nextStarted: .nextStarted
            case .failed(.refused): .failed(.refused)
            case .failed(.unreachable), .failed(.unplayable): .failed(.unplayable)
            }
    }
}
