import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// A camera in the list: its still, its name and its state. As high as the others next to it.
struct CameraTile: View {
    let row: RowView
    let still: CameraStill?
    /// Nil without a picture.
    let caption: String?
    /// It is open next to the list.
    let isOpen: Bool
    let open: () -> Void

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
                    if let caption { StillCaption(text: caption) }
                }
                .multilineTextAlignment(.leading)
                .padding(Spacing.small)
            }
            // The grid offers the height of the line. The texts would be cut to fit into a part of it.
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
        let picture: String? = if case .missing(let reason)? = still { reason } else { caption }
        return [row.title, row.value, row.detail, picture].compactMap(\.self).joined(separator: ", ")
    }
}
