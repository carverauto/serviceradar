import Accessibility
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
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
        .background(Palette.subtle, ignoresSafeAreaEdges: [])
        .animation(.easeOut(duration: 0.3), value: isLive)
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

/// The line below a live picture: whether it is live, how old the still is, and why there is no live picture.
struct LiveLine: View {
    let live: LiveCamera
    let still: CameraStill?
    /// The camera as its list showed it.
    let state: CameraState
    @Environment(\.pageSide) private var side

    private var isEnded: Bool { if case .ended = live.state { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            FlowLayout(spacing: 12, lineSpacing: Spacing.xsmall) {
                // The state of the camera says why it ended.
                if !(isEnded && state.severity == .critical) { StateWord(state: live.state) }
                if !state.isOnline { CameraMark(state: state) }
                // The age counts on while there is nothing newer.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if let age = still?.age(at: context.date) {
                        Text("Picture from \(age)").font(TypeScale.detail.monospacedDigit())
                            .foregroundStyle(Palette.muted)
                    }
                }
            }
            Problem(text: live.state.message, retry: live.canRetry ? { live.retry() } : nil)
        }
        .padding(.horizontal, side)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .topLeading)
    }
}

private struct StateWord: View {
    let state: LiveCamera.State

    var body: some View {
        switch state {
        case .live: word("record.circle", Status.critical.fill)
        case .ended: word("video.slash", Palette.muted)
        case .connecting, .reconnecting:
            HStack(spacing: Spacing.small) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(state.title).font(TypeScale.label)
            }
            .foregroundStyle(Palette.ink)
        // A sentence says it.
        case .off: EmptyView()
        }
    }

    private func word(_ symbol: String, _ color: Color) -> some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: symbol).font(.system(size: 16, weight: .bold)).foregroundStyle(color)
                .accessibilityHidden(true)
            Text(state.title).font(TypeScale.label).foregroundStyle(Palette.ink)
        }
        .accessibilityElement(children: .combine)
    }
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
