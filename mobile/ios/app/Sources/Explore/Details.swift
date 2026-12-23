import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// The rows of a section that loads when the user gets to see it. Without `empty`, nothing stands for
/// nothing.
struct PartRows<Value: Equatable & Sendable, Content: View>: View {
    let part: Part<Value>
    /// The installation's.
    let name: String
    var empty: String?
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch part.state {
        case .loading:
            ProgressView()
                .accessibilityLabel("Loading")
                .frame(maxWidth: .infinity)
                .onAppear { part.show() }
        case .empty:
            if let empty {
                Text(empty).font(TypeScale.body).foregroundStyle(Palette.muted).listRowSeparator(.hidden)
            }
        case .failed(let error):
            Problem(text: error.message(for: name)) { part.retry() }
        case .shown(let value, let failure):
            if let failure { Problem(text: failure.message(for: name)) { part.retry() } }
            content(value)
        }
    }
}

/// A row that leads somewhere.
struct OpenRow: View {
    let row: RowView
    var symbol = "chevron.forward"
    let open: () -> Void

    var body: some View {
        Button {
            open()
        } label: {
            HStack(spacing: Spacing.small) {
                RowItem(row: row, isShort: true)
                Image(systemName: symbol).foregroundStyle(Palette.muted).accessibilityHidden(true)
            }
            .foregroundStyle(Palette.ink)
        }
    }
}

/// A row that shows everything there is to say about it over the screen.
struct DetailedRow: View {
    let row: RowView
    @State private var isOpen = false

    var body: some View {
        if row.fields.isEmpty {
            RowItem(row: row).accessibilityElement(children: .combine)
        } else {
            Button {
                isOpen = true
            } label: {
                RowItem(row: row).foregroundStyle(Palette.ink)
            }
            .accessibilityHint("Show details")
            .sheet(isPresented: $isOpen) { SheetView { RowDetails(row: row) } }
        }
    }
}

struct FieldRows: View {
    let fields: [RowView.Field]

    var body: some View {
        ForEach(Array(fields.enumerated()), id: \.offset) { _, field in FieldRow(field: field) }
    }
}

/// A value with its name. It can be selected and copied.
struct FieldRow: View {
    let field: RowView.Field
    @State private var showsAll = false
    @Environment(\.dynamicTypeSize) private var textSize

    /// Such as an ID, which gets smaller before it breaks.
    private var isOneWord: Bool {
        !textSize.isAccessibilitySize && field.value.count <= 44 && !field.value.contains(where: \.isWhitespace)
    }

    var body: some View {
        let text = LongText(field.value)
        VStack(alignment: .leading, spacing: Spacing.xsmall) {
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                Text(field.label).font(TypeScale.caption).foregroundStyle(Palette.muted)
                Text(showsAll ? field.value : text.start).font(TypeScale.body).textSelection(.enabled)
                    .lineLimit(isOneWord ? 1 : nil).minimumScaleFactor(0.6)
            }
            .accessibilityElement(children: .combine)
            if !text.isComplete, !showsAll {
                Button("Show all") { showsAll = true }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Palette.brand)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Goes to something else that has to do with what is shown.
struct LinkRow: View {
    let title: String
    let open: () -> Void

    var body: some View {
        Button(title) { open() }.foregroundStyle(Palette.brand).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The page of the thing in the web interface. Nothing when it has none.
struct PageRow: View {
    let webPath: String?
    let place: Place

    var body: some View {
        if let webPath, place.hasPage(webPath) { LinkRow(title: "Open in browser") { place.openPage(webPath) } }
    }
}

/// What a row leads to besides itself.
struct RecordLinks: View {
    let view: RecordView
    let place: Place

    var body: some View {
        if let id = view.traceID, place.access.canSee(.traces) {
            LinkRow(title: "Open trace") { place.screens.openTrace(id, in: place.tab) }
        }
        if let uid = view.deviceUID, place.access.canSee(.devices) {
            LinkRow(title: "Open device") { place.screens.openDevice(uid, title: "", in: place.tab) }
        }
        PageRow(webPath: view.webPath, place: place)
    }
}
