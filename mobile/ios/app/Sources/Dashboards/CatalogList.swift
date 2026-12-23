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
                Section { Problem(text: message, retry: retry) }.pageRows()
            }
            ForEach(view.sections) { section in
                PageSection(section.title) {
                    ForEach(section.rows) { row in CatalogRow(row: row, actions: actions) }
                }
                .pageRows()
            }
            if view.hasMore { NextPage(list: list) }
        }
        .screenBackground()
        .overlay {
            if view.isLoading { ProgressView().accessibilityLabel("Loading") }
        }
        .refreshable { await list.refresh() }
        .notice(view.notice, retry: retry)
    }

    private var retry: (() -> Void)? { view.canRetry ? { Task { await list.retry() } } : nil }
}

struct CatalogRow: View {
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
                        note: entry.opensInApp ? nil : "Opens in the browser")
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
        HStack(spacing: 14) {
            // The largest text needs the room.
            if !textSize.isAccessibilitySize {
                Image(systemName: symbol).font(.system(size: 19)).foregroundStyle(Palette.ink).frame(width: 26)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(TypeScale.heading).foregroundStyle(Palette.ink)
                if let detail { Text(detail).font(TypeScale.detail).foregroundStyle(Palette.muted) }
                if let note { Text(note).font(TypeScale.detail).foregroundStyle(Palette.muted) }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if let ending { Image(systemName: ending).foregroundStyle(Palette.muted).accessibilityHidden(true) }
        }
        .frame(minHeight: 40)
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
        .foregroundStyle(isFavorite ? Palette.brand : Palette.ink)
        .accessibilityLabel(Text(verbatim: isFavorite ? "Remove favorite \(title)" : "Favorite \(title)"))
    }
}
