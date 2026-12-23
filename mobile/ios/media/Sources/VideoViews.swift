import AVFoundation
import SwiftUI
import WebRTC

/// Shows the whole picture of a live viewer in the middle of its space.
public struct LiveVideoView: View {
    private let viewer: LiveViewer
    private let pictureInPicture: LivePictureInPicture?

    /// With `pictureInPicture`, the picture stays on the screen when the user leaves the app.
    public init(viewer: LiveViewer, pictureInPicture: LivePictureInPicture? = nil) {
        self.viewer = viewer
        self.pictureInPicture = pictureInPicture
    }

    public var body: some View {
        // A viewer has a view of its own.
        LiveVideo(viewer: viewer, pictureInPicture: pictureInPicture).id(ObjectIdentifier(viewer))
    }
}

private struct LiveVideo: UIViewRepresentable {
    let viewer: LiveViewer
    let pictureInPicture: LivePictureInPicture?

    func makeCoordinator() -> LiveViewer { viewer }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFit
        viewer.show(view)
        pictureInPicture?.leave(from: view)
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {}

    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: LiveViewer) { coordinator.hide(view) }
}

/// Shows the whole picture of a recording player in the middle of its space.
public struct RecordingVideoView: View {
    private let player: RecordingPlayer

    public init(player: RecordingPlayer) { self.player = player }

    public var body: some View { RecordingVideo(player: player) }
}

private struct RecordingVideo: UIViewRepresentable {
    let player: RecordingPlayer

    func makeUIView(context: Context) -> PlayerView { PlayerView() }

    func updateUIView(_ view: PlayerView, context: Context) { view.playerLayer?.player = player.player }

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) { view.playerLayer?.player = nil }
}

private final class PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    /// It fits the whole picture by default.
    var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
}
