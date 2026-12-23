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
        .toolbar { TopButton { Button("Search", systemImage: "magnifyingglass") { openSearch() } } }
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
        .pageRows()
        .listRowSeparator(.hidden)
    }

    private func step(_ title: String, open: @escaping () -> Void) -> some View {
        HStack(spacing: Spacing.small) {
            Button(title) { open() }.foregroundStyle(Palette.brand)
            Text("/").foregroundStyle(Palette.muted).accessibilityHidden(true)
        }
    }
}

struct SearchView: View {
    @Bindable var search: SearchScreen
    let name: String
    let actions: CatalogActions

    var body: some View {
        CatalogList(view: search.results(installation: name), list: search.list, actions: actions) {
            SearchField(prompt: "Folders and dashboards", text: $search.text, startsTyping: true)
                .pageRows()
                .listRowSeparator(.hidden)
        }
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
    }
}
