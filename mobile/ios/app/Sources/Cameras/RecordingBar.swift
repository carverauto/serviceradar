import ServiceRadarCameras
import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// The buttons to move in the recordings, below the page.
struct RecordingBar: View {
    let recordings: Recordings
    @Environment(\.pageSide) private var side

    var body: some View {
        let isPlaying = recordings.state == .playing
        HStack(spacing: 0) {
            round("Previous recording", "backward.end.fill") { recordings.stepBack() }
            Spacer(minLength: 8)
            round("Back 10 seconds", "gobackward.10") { recordings.skip(seconds: -10) }
            Spacer(minLength: 8)
            Button {
                if isPlaying { recordings.pause() } else { recordings.play() }
            } label: {
                Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Palette.canvas)
                    .frame(width: 92, height: 56)
                    .background(Palette.ink, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(StepStyle())
            Spacer(minLength: 8)
            round("Forward 10 seconds", "goforward.10") { recordings.skip(seconds: 10) }
            Spacer(minLength: 8)
            round("Next recording", "forward.end.fill") { recordings.stepForward() }
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, side)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background {
            Palette.surface.ignoresSafeArea().overlay(alignment: .top) { Palette.line.frame(height: 0.5) }
        }
    }

    private func round(_ name: String, _ symbol: String, step: @escaping () -> Void) -> some View {
        Button(name, systemImage: symbol, action: step).buttonStyle(RoundStyle(size: 50))
    }
}

/// The style of the system fades after a tap, and the button then glides behind when its place changes meanwhile.
private struct StepStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.5 : 1)
            .transaction { $0.animation = nil }
    }
}
