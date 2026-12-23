import Accessibility
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarMedia
import SwiftUI
import UIKit

/// The live picture, and the still until it is here.
struct LivePicture: View {
    let live: LiveCamera
    let still: CameraStill?
    /// The camera's.
    let name: String
    let size: CGSize
    @Environment(\.displayScale) private var scale
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let isLive = live.state == .live
        let connection = live.connection as? DeviceLiveConnection
        PicturePlace {
            // Only a picture that is there can go on over other apps, so its view waits for it too.
            if isLive, let connection {
                LiveVideoView(viewer: connection.viewer, pictureInPicture: connection.pictureInPicture)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: "Live picture of \(name)"))
                    .accessibilityAddTraits(.isImage)
                    .transition(.identity)
            }
            if !isLive {
                PicturePlace { StillPicture(still: still, label: "Picture of \(name)") }
                    // The new view has its first picture before the still is gone.
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Palette.subtle)
        .animation(.easeOut(duration: 0.3), value: isLive)
        .overlay(alignment: .bottomLeading) { StateMark(state: live.state).padding(Spacing.small) }
        .keepsScreenOn(isLive)
        .onChange(of: size, initial: true) {
            live.tile = PixelSize(width: max(Int(size.width * scale), 1), height: max(Int(size.height * scale), 1))
        }
        .onChange(of: live.state) {
            // Nothing else tells somebody who cannot see the screen.
            if scenePhase == .active { AccessibilityNotification.Announcement(live.state.spoken).post() }
        }
        .onChange(of: scenePhase) {
            // The user is back, and sees the picture here.
            if scenePhase == .active { connection?.pictureInPicture?.stop() }
        }
    }
}

extension LiveCamera.State {
    fileprivate var spoken: String { [title, message].compactMap(\.self).joined(separator: ". ") }
}

private struct StateMark: View {
    let state: LiveCamera.State

    var body: some View {
        switch state {
        case .live: StatusMark(severity: .ok, word: state.title)
        case .ended: StatusMark(severity: .warning, word: state.title)
        case .connecting, .reconnecting: waiting
        // A sentence says it.
        case .off: EmptyView()
        }
    }

    private var waiting: some View {
        HStack(spacing: Spacing.xsmall) {
            ProgressView().controlSize(.small).tint(Status.unknown.foreground).accessibilityHidden(true)
            // One word, which cannot wrap.
            Text(state.title).lineLimit(1).minimumScaleFactor(0.5)
        }
        .font(TypeScale.label)
        .foregroundStyle(Status.unknown.foreground)
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xsmall)
        .background(Status.unknown.background, in: RoundedRectangle(cornerRadius: Radius.small))
    }
}

/// When the still was taken, and why there is no live picture.
struct LiveNotes: View {
    let live: LiveCamera
    let still: CameraStill?
    private var captions = StillCaptions()

    init(live: LiveCamera, still: CameraStill?) {
        self.live = live
        self.still = still
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            if let caption = captions.caption(of: still) { StillCaption(text: caption) }
            if let message = live.state.message {
                Problem(text: message, retry: hasEnded ? { live.retry() } : nil)
            }
        }
        .padding(.horizontal, Spacing.medium)
    }

    private var hasEnded: Bool { if case .ended = live.state { true } else { false } }
}

extension View {
    /// The phone does not lock by itself while the user only watches.
    fileprivate func keepsScreenOn(_ isOn: Bool) -> some View { modifier(KeepsScreenOn(isOn: isOn)) }
}

private struct KeepsScreenOn: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { set(isOn) }
            .onChange(of: isOn) { set(isOn) }
            .onDisappear { set(false) }
    }

    private func set(_ isOn: Bool) { UIApplication.shared.isIdleTimerDisabled = isOn }
}
