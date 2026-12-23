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

    /// `lists` have their rows one below the other, and only the last one can go on. `empty` is what to say without rows,
    /// and `name` the installation's name. `countsFailure` is why the numbers above the rows are old, and `goodAt` when
    /// all of it was new.
    @MainActor init(
        _ lists: [RowList], _ rows: [ExploreRow], empty: String, refreshes: Bool, name: String,
        countsFailure: APIError? = nil, goodAt: Date? = nil, _ context: RowContext
    ) {
        let last = lists[lists.count - 1]
        let results = last.results
        let error = lists.lazy.compactMap(\.failure).first ?? (rows.isEmpty ? nil : countsFailure)
        let reason = error?.message(for: name, query: last.text)
        self.rows = rows
        // A page can be empty although there are more.
        let isWaiting = lists.map(\.results).contains { results in
            results.pages.isEmpty || results.phase == .loadingFirst || results.phase == .loadingMore || results.hasMore
        }
        isLoading = rows.isEmpty && error == nil && isWaiting
        message = rows.isEmpty && !isLoading ? reason ?? empty : nil
        failure =
            rows.isEmpty
            ? nil : reason.map { "\($0)\(goodAt.map { " This is from \(context.point($0))." } ?? "")" }
        notes = [results.pages.first?.notice, last.cutNote].compactMap(\.self)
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

private func noDevicesText(_ name: String) -> String {
    "No devices yet. Open \(name) on a computer to add the first ones."
}

extension ListScreen {
    public func contents(installation name: String, _ context: RowContext) -> ListContents {
        ListContents(
            [rows], list.pages.rows(rows.results.pages, context),
            empty: query == ExploreQuery(.devices)
                ? noDevicesText(name)
                : list.emptyText + (query?.time == nil ? "" : " Try a longer time range."), refreshes: true,
            name: name, context)
    }

    /// What to say under the search field.
    public var searchNote: String? { list.searchNote(for: searchText) }
}

extension DevicesScreen {
    public func contents(installation name: String, _ context: RowContext) -> ListContents {
        guard isOverview else { return list.contents(installation: name, context) }
        return ListContents(
            [list.rows], ExploreList.devices.pages.rows(list.rows.results.pages, context),
            empty: noDevicesText(name), refreshes: true, name: name, countsFailure: tally == nil ? nil : counts.failure,
            goodAt: goodAt, context)
    }

    /// The server answered that there is no device.
    public var isEmpty: Bool {
        let results = list.rows.results
        return isOverview && !isAsking && results.phase == .idle && !results.pages.isEmpty
            && results.pages.allSatisfy(\.rows.isEmpty) && !results.hasMore && (tally?.counts.all ?? 0) == 0
    }
}

extension ResultScreen {
    public func contents(installation name: String, _ context: RowContext) -> (LineChart?, ListContents) {
        let view = ResultView(rows.results.pages, text: text, context)
        return (
            view.chart,
            ListContents(
                [rows], view.rows, empty: "The query has no rows.", refreshes: false, name: name, context)
        )
    }
}
