import ServiceRadarCameras
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarMedia
import ServiceRadarUI
import SwiftUI

/// The recordings of one day: the picture, the timeline and the few buttons to move with.
struct RecordingsPart<Choice: View>: View {
    let recordings: Recordings
    /// The name of the camera.
    let camera: String
    /// The name of the installation.
    let installation: String
    let picture: CGSize
    /// Comes below the picture.
    @ViewBuilder let choice: () -> Choice
    @Environment(\.pageSide) private var side
    /// Where the finger is on the timeline.
    @State private var finger: Date?

    var body: some View {
        RecordingPicture(recordings: recordings, camera: camera, isScrubbing: finger != nil)
            .frame(width: picture.width, height: picture.height)
            .background(Palette.subtle)
        choice()
        VStack(alignment: .leading, spacing: Spacing.medium) {
            DayChoice(day: recordings.day) { recordings.open($0) }
            PartRows(part: recordings.timeline, name: installation, empty: Recordings.emptyText) { recorded in
                RecordingControls(recordings: recordings, recorded: recorded, finger: $finger)
            }
            if recordings.state == .failed { Problem(text: Recordings.failedText) { recordings.retry() } }
        }
        .padding(.horizontal, side)
    }
}

private struct RecordingPicture: View {
    let recordings: Recordings
    let camera: String
    let isScrubbing: Bool

    var body: some View {
        PicturePlace {
            if let player = recordings.player as? DeviceRecordingPlayer {
                RecordingVideoView(player: player.video)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: "Recording of \(camera)"))
                    .accessibilityAddTraits(.isImage)
            }
            // The player keeps its last picture, which can be of another time.
            if isScrubbing {
                PicturePlace {
                    if let file = recordings.thumbnails.picture { JPEGPicture(file: file) }
                    if let message = recordings.thumbnails.message { PictureText(text: message) }
                }
            } else if recordings.position == nil {
                PicturePlace {
                    if recordings.timeline.value != nil {
                        PictureText(text: "Choose a time, or play the day from its first recording.")
                    }
                }
            } else if recordings.state == .gap {
                PicturePlace { PictureText(text: "Nothing was recorded at this time.") }
            } else if recordings.state == .failed {
                PicturePlace {}
            } else if recordings.isLoading {
                ProgressView().accessibilityLabel("Loading")
            }
        }
    }
}

/// The timeline of a day with recordings, and the ways to move in it.
private struct RecordingControls: View {
    let recordings: Recordings
    let recorded: RecordedTime
    @Binding var finger: Date?
    private var reading = Reading()

    init(recordings: Recordings, recorded: RecordedTime, finger: Binding<Date?>) {
        self.recordings = recordings
        self.recorded = recorded
        _finger = finger
    }

    var body: some View {
        let time = finger ?? recordings.position
        VStack(spacing: Spacing.medium) {
            // It has its place from the start. The buttons would move when the first time appears.
            Text(reading.second(time ?? recordings.day.time.lowerBound))
                .font(TypeScale.title.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .opacity(time == nil ? 0 : 1)
                .accessibilityHidden(time == nil)
            RecordingTimeline(day: recordings.day, recorded: recorded, time: time) {
                finger = $0
                if let time = $0 {
                    recordings.thumbnails.show(time, in: recorded)
                } else {
                    recordings.thumbnails.hide()
                }
            } jump: {
                recordings.jump(to: $0)
            }
            ViewThatFits(in: .horizontal) {
                buttons
                buttons.dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            if let next = recordings.nextStart {
                Button("Go to \(reading.formats.time(next))") { recordings.jump(to: next) }.buttonStyle(.chip)
            }
            TimeChoice(time: time ?? recordings.day.time.lowerBound) { recordings.jump(to: $0) }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: recordings.day) { finger = nil }
    }

    private var buttons: some View {
        let isPlaying = recordings.state == .playing
        return HStack(spacing: Spacing.large) {
            stepButton("Previous recording", "backward.end.fill") { recordings.stepBack() }
            Button {
                if isPlaying { recordings.pause() } else { recordings.play() }
            } label: {
                Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
                    .labelStyle(.iconOnly)
                    .font(TypeScale.title)
                    .padding(Spacing.small)
            }
            .buttonStyle(PillStyle(.main))
            .buttonBorderShape(.circle)
            .foregroundStyle(Palette.onBrand)
            stepButton("Next recording", "forward.end.fill") { recordings.stepForward() }
        }
    }

    private func stepButton(_ name: String, _ symbol: String, step: @escaping () -> Void) -> some View {
        Button(action: step) {
            Label(name, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(TypeScale.title)
                .padding(Spacing.small)
                .contentShape(Rectangle())
        }
        .buttonStyle(StepStyle())
        .foregroundStyle(Palette.brand)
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
