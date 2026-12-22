import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// What a tap in a list of dashboards does. A nil folder is the root.
struct CatalogActions {
    let openFolder: (_ id: String?, _ title: String) -> Void
    /// Also for a dashboard that runs only in the browser.
    let openDashboard: (DashboardEntry) -> Void
    let setFavorite: (DashboardEntry, Bool) -> Void
}

/// Folders and dashboards, with what there is to say about the list itself.
struct CatalogList<Page: ResultPage, Header: View>: View {
    let view: CatalogView
    let list: PagedList<Page>
    let actions: CatalogActions
    @ViewBuilder let header: () -> Header

    var body: some View {
        List {
            header()
            if let message = view.message {
                Section { problem(message) }.listRowBackground(Palette.surface)
            }
            ForEach(view.sections) { section in
                Section(section.title) {
                    ForEach(section.rows) { row in CatalogRow(row: row, actions: actions) }
                }
                .listRowBackground(Palette.surface)
            }
            if view.hasMore {
                ProgressView()
                    .accessibilityLabel("Loading")
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    // For each page, and again when a refresh took the place of the request for it.
                    .id(list.pages.count)
                    .task(id: list.phase) { await list.loadMore() }
            }
        }
        .screenBackground()
        .overlay {
            if view.isLoading { ProgressView().accessibilityLabel("Loading") }
        }
        .refreshable { await list.refresh() }
        .safeAreaInset(edge: .top, spacing: 0) {
            // Above the list, because the user can be at its end when the next page fails.
            if let notice = view.notice {
                VStack(alignment: .leading, spacing: Spacing.small) { problem(notice) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.medium)
                    .background(Palette.canvas)
            }
        }
    }

    @ViewBuilder private func problem(_ text: String) -> some View {
        Text(text).font(TypeScale.body).foregroundStyle(Palette.muted)
        if view.canRetry {
            Button("Try again") { Task { await list.retry() } }.foregroundStyle(Palette.brand)
        }
    }
}

private struct CatalogRow: View {
    let row: CatalogView.Row
    let actions: CatalogActions

    var body: some View {
        switch row.item {
        case .folder(let folder):
            Button {
                actions.openFolder(folder.id, folder.title)
            } label: {
                RowLabel(symbol: "folder", title: row.title, detail: row.detail, ending: "chevron.forward")
            }
            .accessibilityHint("Folder")
        case .dashboard(let entry):
            HStack(spacing: Spacing.small) {
                Button {
                    actions.openDashboard(entry)
                } label: {
                    RowLabel(
                        symbol: "square.grid.2x2", title: row.title, detail: row.detail,
                        note: entry.type == .package ? "Opens in the browser" : nil)
                }
                FavoriteButton(title: row.title, isFavorite: entry.isFavorite) { actions.setFavorite(entry, $0) }
            }
            // Without a style of their own, a tap on the row presses both buttons.
            .buttonStyle(.borderless)
        }
    }
}

struct RowLabel: View {
    let symbol: String
    let title: String
    var detail: String?
    var note: String?
    var ending: String?
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        HStack(spacing: Spacing.medium) {
            // The largest text needs the room.
            if !textSize.isAccessibilitySize {
                Image(systemName: symbol).foregroundStyle(Palette.brand).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                Text(title).font(TypeScale.body).foregroundStyle(Palette.ink)
                if let detail { Text(detail).font(TypeScale.caption).foregroundStyle(Palette.muted) }
                if let note { Text(note).font(TypeScale.caption).foregroundStyle(Palette.muted) }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if let ending { Image(systemName: ending).foregroundStyle(Palette.muted).accessibilityHidden(true) }
        }
        .contentShape(Rectangle())
    }
}

/// Says for a screen reader which dashboard it is about, and what a tap does.
struct FavoriteButton: View {
    let title: String
    let isFavorite: Bool
    let change: (Bool) -> Void

    var body: some View {
        Button {
            change(!isFavorite)
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
        }
        .foregroundStyle(Palette.brand)
        .accessibilityLabel(Text(verbatim: isFavorite ? "Remove favorite \(title)" : "Favorite \(title)"))
    }
}
