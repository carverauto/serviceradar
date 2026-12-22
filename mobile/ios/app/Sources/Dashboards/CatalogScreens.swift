import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

// `name` is the installation's, for messages.

struct FolderView: View {
    let folder: FolderScreen
    let name: String
    let actions: CatalogActions
    let openSearch: () -> Void

    var body: some View {
        CatalogList(view: folder.contents(installation: name), list: folder.list, actions: actions) {
            if folder.id != nil { breadcrumb }
        }
        .task { await folder.load() }
        .navigationTitle(folder.title.isEmpty ? "Dashboards" : folder.title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Search", systemImage: "magnifyingglass") { openSearch() }
            }
        }
    }

    /// The way from the root to this folder, without the folder itself.
    private var breadcrumb: some View {
        FlowLayout(spacing: Spacing.small, lineSpacing: Spacing.small) {
            step("Dashboards") { actions.openFolder(nil, "") }
            ForEach(folder.parents, id: \.id) { parent in
                step(parent.title) { actions.openFolder(parent.id, parent.title) }
            }
        }
        .buttonStyle(.borderless)
        .font(TypeScale.label)
        .listRowBackground(Color.clear)
    }

    private func step(_ title: String, open: @escaping () -> Void) -> some View {
        HStack(spacing: Spacing.small) {
            Button(title) { open() }.foregroundStyle(Palette.brand)
            Text("/").foregroundStyle(Palette.muted).accessibilityHidden(true)
        }
    }
}

/// The start of the Home tab when the home dashboard is not one that the app shows.
struct FavoritesView: View {
    let link: HomeLink?
    let folder: FolderScreen
    let name: String
    let actions: CatalogActions
    let openPage: (String) -> Void

    var body: some View {
        CatalogList(view: folder.favorites(installation: name), list: folder.list, actions: actions) {
            if let link {
                Section("Your home dashboard") {
                    Button {
                        openPage(link.webPath)
                    } label: {
                        RowLabel(
                            symbol: "house", title: link.title, note: "Opens in the browser",
                            ending: "arrow.up.forward.square")
                    }
                }
                .listRowBackground(Palette.surface)
            }
        }
        .task { await folder.load() }
    }
}

struct SearchView: View {
    @Bindable var search: SearchScreen
    let name: String
    let actions: CatalogActions
    @State private var isSearching = true

    var body: some View {
        CatalogList(view: search.results(installation: name), list: search.list, actions: actions) {}
            .searchable(
                text: $search.text, isPresented: $isSearching, placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Folders and dashboards"
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
    }
}
