import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// A camera in the list: its still, its name and its state.
struct CameraTile: View {
    let row: RowView
    let still: CameraStill?
    /// It is open next to the list.
    let isOpen: Bool
    let open: () -> Void
    private var reading = Reading()

    init(row: RowView, still: CameraStill?, isOpen: Bool, open: @escaping () -> Void) {
        self.row = row
        self.still = still
        self.isOpen = isOpen
        self.open = open
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.surface)
        Button {
            open()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                PicturePlace { StillPicture(still: still, isFilling: true) }
                VStack(alignment: .leading, spacing: Spacing.xsmall) {
                    Text(row.title).font(TypeScale.label).foregroundStyle(Palette.ink)
                    if let status = row.status { StatusMark(severity: status, word: row.value) }
                    if let detail = row.detail {
                        Text(detail).font(TypeScale.caption).foregroundStyle(Palette.muted)
                    }
                    StillTime(still: still)
                }
                .multilineTextAlignment(.leading)
                .padding(Spacing.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isOpen ? Palette.selected : Palette.surface)
            .clipShape(shape)
            .overlay { shape.strokeBorder(isOpen ? Palette.brand : Palette.line) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: spoken))
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    /// The name first, although the picture is above it.
    private var spoken: String {
        let picture: String? =
            if case .missing(let reason)? = still { reason } else { still?.time(reading.formats) }
        return [row.title, row.value, row.detail, picture].compactMap(\.self).joined(separator: ", ")
    }
}

extension CameraStill {
    /// Nil without a picture.
    func time(_ formats: Formats) -> String? {
        if case .picture(_, let time) = self { "Picture from \(formats.dateTime(time))" } else { nil }
    }
}
