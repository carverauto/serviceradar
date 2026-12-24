import ServiceRadarCore
import ServiceRadarDashboards

/// What a list of folders and dashboards shows.
public struct CatalogView: Equatable, Sendable {
    public struct Section: Equatable, Identifiable, Sendable {
        public let title: String
        public let rows: [Row]

        public var id: String { title }
    }

    /// The ID is unique in the list.
    public struct Row: Equatable, Identifiable, Sendable {
        public enum Item: Equatable, Sendable {
            case folder(Folder)
            case dashboard(DashboardEntry)
        }

        public let id: String
        public let item: Item
        public let detail: String?

        public var title: String {
            switch item {
            case .folder(let folder): folder.title
            case .dashboard(let entry): entry.title
            }
        }
    }

    public let sections: [Section]
    /// Stands in place of the sections when there are none.
    public let message: String?
    /// Why the last request failed, although there are sections.
    public let notice: String?
    public let canRetry: Bool
    /// There is nothing to show yet.
    public let isLoading: Bool
    /// The user can scroll on.
    public fileprivate(set) var hasMore: Bool

    /// `empty` is what to say about an empty list, or nil when that is not known yet.
    @MainActor fileprivate init<Page>(_ list: PagedList<Page>, _ all: [Section], empty: String?, installation: String) {
        sections = all.filter { !$0.rows.isEmpty }
        var failure: String?
        if case .failed(let error) = list.phase { failure = error.message(for: installation) }
        let isWaiting = empty == nil || list.phase == .loadingFirst || list.phase == .loadingMore
        isLoading = sections.isEmpty && failure == nil && isWaiting
        message = sections.isEmpty && !isLoading ? failure ?? empty : nil
        notice = sections.isEmpty ? nil : failure
        canRetry = failure != nil
        hasMore = list.hasMore && failure == nil
    }
}

/// `installation` is the name to use in messages.
@MainActor
extension FolderScreen {
    public func contents(installation: String) -> CatalogView {
        let pages = list.pages
        return CatalogView(
            list,
            [
                .init(title: "Favorites", rows: dashboards("favorite", pages.flatMap(\.favorites), withPath: true)),
                .init(title: "Folders", rows: folders(pages.flatMap(\.folders), withPath: false)),
                .init(
                    title: "Dashboards", rows: dashboards("dashboard", pages.flatMap(\.dashboards), withPath: false)),
                .init(title: "Templates", rows: dashboards("template", pages.flatMap(\.templates), withPath: false)),
            ],
            empty: pages.isEmpty ? nil : id == nil ? "There are no dashboards yet." : "This folder is empty.",
            installation: installation)
    }

    public func favorites(installation: String) -> CatalogView {
        let rows = dashboards("favorite", list.pages.flatMap(\.favorites), withPath: true)
        var view = CatalogView(
            list, [.init(title: "Favorites", rows: rows)],
            empty: list.pages.isEmpty
                ? nil : "You have no favorites yet. Mark a dashboard as a favorite to see it here.",
            installation: installation)
        // The other lists of the root go on after the last favorite.
        if list.pages.last?.favorites.isEmpty != false { view.hasMore = false }
        return view
    }

    /// The folders on the way to this one, without itself.
    public var parents: [FolderLink] {
        list.pages.first?.breadcrumbs.filter { $0.id != id } ?? []
    }
}

@MainActor
extension SearchScreen {
    public func results(installation: String) -> CatalogView {
        CatalogView(
            list,
            [
                .init(title: "Folders", rows: folders(list.pages.flatMap(\.folders), withPath: true)),
                .init(
                    title: "Dashboards",
                    rows: dashboards("dashboard", list.pages.flatMap(\.dashboards), withPath: true)),
            ],
            empty: query.isEmpty
                ? "Search for folders and dashboards." : "Nothing was found for \"\(query)\".",
            installation: installation)
    }
}

// A list that changed between two pages can have an entry on both.

private func folders(_ folders: [Folder], withPath: Bool) -> [CatalogView.Row] {
    var known: Set<String> = []
    return folders.filter { known.insert($0.id).inserted }.map {
        CatalogView.Row(id: "folder/\($0.id)", item: .folder($0), detail: withPath ? pathText($0.path) : nil)
    }
}

private func dashboards(_ list: String, _ entries: [DashboardEntry], withPath: Bool) -> [CatalogView.Row] {
    var known: Set<String> = []
    return entries.compactMap { entry in
        let id = "\(list)/\(entry.type.rawValue)/\(entry.id)"
        guard known.insert(id).inserted else { return nil }
        let description = entry.description?.isEmpty == false ? entry.description : nil
        return CatalogView.Row(
            id: id, item: .dashboard(entry), detail: withPath ? pathText(entry.path) ?? description : description)
    }
}

private func pathText(_ path: [FolderLink]) -> String? {
    path.isEmpty ? nil : path.map(\.title).joined(separator: " / ")
}
