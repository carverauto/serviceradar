import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// A camera in the list with its still. A tap opens it.
struct CameraTile: View {
    enum Shape {
        /// The picture has the whole width, and its words stand below it.
        case large
        case small
        /// A small picture beside the words.
        case row
    }

    let row: RowView
    let state: CameraState
    let still: CameraStill?
    let shape: Shape
    /// It is open next to the list.
    let isOpen: Bool
    let open: () -> Void
    @Environment(\.pageSide) private var side

    var body: some View {
        Button {
            open()
        } label: {
            Group {
                switch shape {
                case .large, .small: tile
                case .row: line
                }
            }
            .multilineTextAlignment(.leading)
            .background(isOpen ? Palette.selected : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: spoken))
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    private var tile: some View {
        VStack(alignment: .leading, spacing: 0) {
            PicturePlace { StillPicture(still: still, isFilling: true) }
            words
                .padding(.horizontal, shape == .large ? side : min(side, Spacing.side))
                .padding(.top, 9)
                .padding(.bottom, 14)
        }
        // The grid offers the height of the line. The texts would be cut to fit into a part of it.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var line: some View {
        HStack(spacing: 14) {
            ZStack {
                Palette.subtle
                if case .picture = still {
                    StillPicture(still: still, isFilling: true)
                } else {
                    Image(systemName: "video.slash").foregroundStyle(Palette.muted)
                }
            }
            .frame(width: 104, height: 58.5)
            .clipShape(.rect(cornerRadius: Radius.small))
            words
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").foregroundStyle(Palette.muted)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, side)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            NameText(row.title).font(TypeScale.label.weight(.semibold)).foregroundStyle(Palette.ink)
            if !state.isOnline { CameraMark(state: state) }
            if let pictureText {
                Text(verbatim: pictureText).font(TypeScale.caption).foregroundStyle(Palette.muted)
            }
        }
    }

    /// In a row there is no place for the reason why there is no picture.
    private var pictureText: String? {
        switch still {
        case .picture: still?.age(at: Date()).map { "Picture \($0)" }
        // When it was there last says more.
        case .missing(let reason): shape == .row && state.lastActive == nil ? reason : nil
        case nil: nil
        }
    }

    /// The name first, although the picture is above it.
    private var spoken: String {
        let picture: String? = if case .missing(let reason)? = still { reason } else { pictureText }
        return [row.title, state.text, row.detail, picture].compactMap(\.self).joined(separator: ", ")
    }
}

/// The state of a camera that is not online, with the time when it was there last below it.
struct CameraMark: View {
    let state: CameraState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            // The sign of a device. The one of a critical alert is only for alerts.
            if state.severity == .critical {
                HStack(spacing: Spacing.xsmall) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Status.critical.fill)
                        .accessibilityHidden(true)
                    Text(state.word).foregroundStyle(Status.critical.foreground)
                }
                .font(TypeScale.label)
            } else {
                StatusMark(severity: state.severity ?? .unknown, word: state.word)
            }
            if let lastActive = state.lastActive {
                Text(lastActive.prefix(1).uppercased() + lastActive.dropFirst()).font(TypeScale.caption)
                    .foregroundStyle(Palette.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
