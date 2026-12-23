import ServiceRadarCameras
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarMedia
import ServiceRadarUI
import SwiftUI

/// The picture of a recording, or what is in its place.
struct RecordingPicture: View {
    let recordings: Recordings
    /// The name of the camera.
    let camera: String
    let size: CGSize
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
                    if let picture = recordings.thumbnails.picture {
                        JPEGPicture(file: picture)
                    } else if let message = recordings.thumbnails.message {
                        PictureText(text: message)
                    }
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
        .frame(width: size.width, height: size.height)
        .background(Palette.subtle, ignoresSafeAreaEdges: [])
    }
}

/// The line below a recorded picture: when it is from, and the way back to the live one.
struct RecordingLine: View {
    let recordings: Recordings
    /// Where a finger is on the timeline.
    let finger: Date?
    /// Nil for a user who may not see the live picture.
    let backToLive: (() -> Void)?
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var height
    private var reading = Reading()

    init(recordings: Recordings, finger: Date?, backToLive: (() -> Void)?) {
        self.recordings = recordings
        self.finger = finger
        self.backToLive = backToLive
    }

    var body: some View {
        let time = finger ?? recordings.position
        let day = reading.day(recordings.day.time.lowerBound)
        VStack(alignment: .leading, spacing: Spacing.small) {
            if textSize.isAccessibilitySize {
                line(time, day)
                back
            } else {
                HStack(spacing: Spacing.small) {
                    line(time, day).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // A phone on its side has little height and much width.
                    if height == .compact { next }
                    back.fixedSize()
                }
            }
            if recordings.state == .failed { Problem(text: Recordings.failedText) { recordings.retry() } }
            if height != .compact || textSize.isAccessibilitySize { next.padding(.bottom, Spacing.medium) }
        }
        .padding(.horizontal, side)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
    }

    @ViewBuilder private var next: some View {
        if let next = recordings.nextStart {
            Button("Go to \(reading.formats.time(next))") { recordings.jump(to: next) }.buttonStyle(.chip)
        }
    }

    private func line(_ time: Date?, _ day: String) -> some View {
        HStack(spacing: 9) {
            if !textSize.isAccessibilitySize {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 16, weight: .medium))
                    .accessibilityHidden(true)
            }
            Text(verbatim: words(time, day))
                .font(TypeScale.label.monospacedDigit())
        }
        .foregroundStyle(Palette.ink)
    }

    private func words(_ time: Date?, _ day: String) -> String {
        let day =
            recordings.state == .gap && finger == nil ? day.prefix(1).uppercased() + day.dropFirst() : "Recorded \(day)"
        return ([day] + [time].compactMap { $0.map(reading.second) }).joined(separator: ", ")
    }

    @ViewBuilder private var back: some View {
        if let backToLive { Button("Back to live", action: backToLive).buttonStyle(PillStyle(.second)) }
    }
}

/// The recordings of one day, with the ways to another day and to a time.
struct RecordingsDay: View {
    let recordings: Recordings
    /// The name of the installation.
    let installation: String
    /// The picture above is recorded, and not live.
    let isShown: Bool
    @Binding var finger: Date?
    /// Scrolls to an hour of the day.
    let showRow: (Date) -> Void
    /// The user chose a time.
    let jump: (Date) -> Void
    /// The user wants to see the recordings of another day.
    let open: (RecordingDay) -> Void
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("Recordings") { DayChoice(day: recordings.day, open: open) }
            if let recorded = recordings.timeline.value, let axis = recordings.axis {
                let layout =
                    textSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                    : AnyLayout(HStackLayout(spacing: Spacing.medium))
                layout {
                    legend("Recorded", isRecorded: true)
                    legend("Not recorded", isRecorded: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    TimeChoice(day: recordings.day, time: recordings.timeToChoose, jump: jump)
                }
                .padding(.horizontal, side)
                .padding(.bottom, 14)
                DayTimeline(
                    axis: axis, recorded: recorded, pictures: recordings.pictures,
                    time: finger ?? (isShown ? recordings.position : nil)
                ) { time in
                    finger = time
                    if let time { recordings.thumbnails.show(time, in: recorded) } else { recordings.thumbnails.hide() }
                } jump: {
                    jump($0)
                } showRow: {
                    showRow($0)
                }
                .padding(.bottom, 24)
            } else {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    PartRows(part: recordings.timeline, name: installation, empty: Recordings.emptyText) { _ in }
                }
                .padding(.horizontal, side)
            }
        }
        .onChange(of: recordings.day) { finger = nil }
    }

    private func legend(_ word: String, isRecorded: Bool) -> some View {
        HStack(spacing: 6) {
            Canvas { context, size in
                let place = CGRect(origin: .zero, size: size)
                if isRecorded {
                    context.fill(Path(roundedRect: place, cornerRadius: 3), with: .color(Palette.chart[0]))
                } else {
                    context.hatch(place, Palette.outline)
                }
            }
            .frame(width: 11, height: 11)
            .accessibilityHidden(true)
            Text(word).font(TypeScale.caption).foregroundStyle(Palette.muted)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}
