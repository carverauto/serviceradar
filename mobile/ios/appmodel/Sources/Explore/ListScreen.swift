import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// A list with its chips and search field, or with a query that the user wrote.
@MainActor @Observable
public final class ListScreen: ScreenModel {
    public let list: ExploreList
    public let rows: RowList
    /// What the server is asked. A query of the user stays exactly as they wrote it.
    public private(set) var text: String
    /// What the chips show. Nil when they cannot say what the text does.
    public private(set) var query: ExploreQuery?
    /// What the user typed. A search starts when they stop for a moment.
    public var searchText = "" { didSet { search() } }

    /// Asks for the rows when it is not this list that knows the query.
    @ObservationIgnored var onAsk: (() -> Void)?
    @ObservationIgnored private let source: ExploreSource
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var pause: Task<Void, Never>?

    init(_ list: ExploreList, text: String, source: ExploreSource) {
        self.list = list
        self.text = text
        self.source = source
        rows = source.rowList()
        query = ExploreQuery.read(list, text)
        searchText = query?.search ?? ""
    }

    /// Called whenever the user sees the screen. Only the first call does something.
    public func load() {
        guard !isOpen else { return }
        isOpen = true
        ask()
    }

    /// Loads the rows, and loads them again as they get old, until the calling task is cancelled. For use
    /// while the screen is visible.
    public func keepFresh() async {
        load()
        await everySecond(source.time) { rows.refreshIfDue() }
    }

    /// Nil takes the filter of the group away.
    public func choose(_ choice: String?, in group: String) { change { $0.choose(choice, in: group) } }

    public func setTime(_ range: TimeRange) { change { $0.setTime(range) } }

    public func removeScope() { change { $0.scope = nil } }

    /// Goes back to what the list starts with.
    public func resetFilters() { show(ExploreQuery(list).text) }

    /// Shows the rows of another query for the same list.
    func show(_ text: String) {
        pause?.cancel()
        self.text = text
        query = ExploreQuery.read(list, text)
        searchText = query?.search ?? ""
        isOpen = true
        ask()
    }

    /// Takes along what the user has typed.
    private func change(_ edit: (inout ExploreQuery) -> Void = { _ in }) {
        pause?.cancel()
        guard var next = query else { return }
        next.setSearch(searchText)
        edit(&next)
        guard next != query else { return }
        query = next
        text = next.text
        ask()
    }

    private func search() {
        pause?.cancel()
        guard var next = query, next.setSearch(searchText), next != query else { return }
        pause = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            change()
        }
    }

    private func ask() {
        if let onAsk { return onAsk() }
        let text = text
        Task { await rows.open(text, pageSize: list.pageSize) }
    }
}
