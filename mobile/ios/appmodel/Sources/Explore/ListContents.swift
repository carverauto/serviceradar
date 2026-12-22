import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// What a list of rows shows, and what there is to say about it.
public struct ListContents: Sendable {
    public let rows: [ExploreRow]
    /// Stands in place of the rows when there are none.
    public let message: String?
    /// Why the last request failed, although there are rows.
    public let failure: String?
    /// What the user has to know to read the rows right.
    public let notes: [String]
    /// How old the rows are.
    public let age: String?
    public let canRetry: Bool
    /// The server refused the query itself.
    public let canEdit: Bool
    /// There is nothing to show yet.
    public let isLoading: Bool
    /// The user can scroll on.
    public let hasMore: Bool

    /// `empty` is what to say about a list without rows, and `name` the installation's name.
    @MainActor init(
        _ list: RowList, _ rows: [ExploreRow], empty: String, refreshes: Bool, name: String, _ context: RowContext
    ) {
        let results = list.results
        let error = list.failure
        let reason = error?.message(for: name)
        self.rows = rows
        // A page can be empty although there are more.
        let isWaiting =
            results.pages.isEmpty || results.phase == .loadingFirst || results.phase == .loadingMore || results.hasMore
        isLoading = rows.isEmpty && error == nil && isWaiting
        message = rows.isEmpty && !isLoading ? reason ?? empty : nil
        failure = rows.isEmpty ? nil : reason
        notes = [results.pages.first?.notice, list.cutNote].compactMap(\.self)
        age = results.refreshedAt.map {
            let isFresh = refreshes && results.pages.count == 1
            return "Updated \(context.formats.time($0)). "
                + (isFresh ? "Refreshes every minute." : "Pull down to refresh.")
        }
        canRetry = error != nil
        canEdit = if case .rejected(let reason) = error { reason != "starrocks_required" } else { false }
        hasMore = results.hasMore && error == nil
    }
}

extension ListScreen {
    public func contents(installation name: String, _ context: RowContext) -> ListContents {
        ListContents(
            rows, list.pages.rows(rows.results.pages, context),
            empty: list.emptyText + (query?.time == nil ? "" : " Try a longer time range."), refreshes: true,
            name: name, context)
    }

    /// What to say under the search field.
    public var searchNote: String? { list.searchNote(for: searchText) }
}

extension InterfacesScreen {
    public func contents(installation name: String, _ context: RowContext) -> ListContents {
        ListContents(
            rows, RowPages.interfaces.rows(rows.results.pages, context), empty: "No interfaces are known.",
            refreshes: true, name: name, context)
    }
}

extension ResultScreen {
    public func contents(installation name: String, _ context: RowContext) -> (LineChart?, ListContents) {
        let view = ResultView(rows.results.pages, text: text, context)
        return (
            view.chart,
            ListContents(
                rows, view.rows, empty: "The query has no rows.", refreshes: false, name: name, context)
        )
    }
}
