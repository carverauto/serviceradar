import AVKit
import WebRTC

/// Keeps the picture of a live view on the screen when the user leaves the app.
///
/// The app needs the background mode `audio` and the audio session category `playback` for it. `onChange` says
/// when the small picture starts and ends.
@MainActor
public final class LivePictureInPicture: NSObject {
    public static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    public private(set) var isActive = false

    private let viewer: LiveViewer
    private let onChange: @MainActor (Bool) -> Void
    private let content = AVPictureInPictureVideoCallViewController()
    // The picture of the normal view cannot be drawn in the background.
    private let picture = RTCPictureInPictureVideoRenderer(frame: .zero)
    private var controller: AVPictureInPictureController?

    public init(viewer: LiveViewer, onChange: @escaping @MainActor (Bool) -> Void) {
        self.viewer = viewer
        self.onChange = onChange
        super.init()
        content.preferredContentSize = CGSize(width: 1920, height: 1080)
        picture.frame = content.view.bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picture.videoGravity = .resizeAspect
        content.view.addSubview(picture)
    }

    public func stop() { controller?.stopPictureInPicture() }

    /// The small picture starts from this view.
    func leave(from view: UIView) {
        guard Self.isSupported else { return }
        let controller = AVPictureInPictureController(
            contentSource: .init(activeVideoCallSourceView: view, contentViewController: content))
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.controller = controller
    }

    private func change(to active: Bool) {
        if active == isActive { return }
        isActive = active
        if active { viewer.show(picture) } else { viewer.hide(picture) }
        onChange(active)
    }
}

// AVKit calls its delegate on the main thread, but its protocol does not say so.
extension LivePictureInPicture: AVPictureInPictureControllerDelegate {
    public nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { change(to: true) }
    }

    public nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error
    ) {
        MainActor.assumeIsolated { change(to: false) }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { change(to: false) }
    }
}
