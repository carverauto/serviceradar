import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The user writes a query.
@MainActor @Observable
public final class EditorScreen: ScreenModel {
    /// Where the answer to a query is shown.
    enum Place: Equatable {
        case list(ExploreList)
        case result
    }

    /// What the editor starts with when the user comes from no list.
    public nonisolated static let start = "in:devices "

    public var text: String { didSet { if text != oldValue { problem = nil } } }
    /// Where the user writes, as the number of UTF-16 units before it, which is how the system counts.
    public var cursor: Int
    /// Why the query cannot be run.
    public private(set) var problem: String?
    public let saved: SavedQueryStore

    private let catalog: Part<SRQLCatalog>

    init(_ text: String, source: ExploreSource) {
        self.text = text
        cursor = text.utf16.count
        saved = source.saved
        catalog = source.catalog
    }

    /// Without the catalog there is nothing to suggest, and nothing to say about it.
    public func load() {
        if case .failed = catalog.state { catalog.retry() } else { catalog.show() }
    }

    public var suggestions: [String] { completion?.words ?? [] }

    public func accept(_ word: String) {
        guard let completion else { return }
        let (changed, place) = completion.applying(word, to: text)
        text = changed
        cursor = place.utf16Offset(in: changed)
    }

    private var completion: Completion? {
        guard let catalog = catalog.value, cursor >= 0, cursor <= text.utf16.count else { return nil }
        return String.Index(utf16Offset: cursor, in: text).samePosition(in: text).map {
            Completion(catalog, text, at: $0)
        }
    }

    /// Where to show the answer. Nil when there is no query to run, which the user is told.
    func place() -> Place? {
        let place = Self.place(for: text)
        problem = place == nil ? "Start with what to search, for example in:logs." : nil
        return place
    }

    nonisolated static func place(for text: String) -> Place? {
        if let list = ExploreList.of(text) { return .list(list) }
        return SRQLText.searchesSomething(text) ? .result : nil
    }
}

/// The answer to a query that has no list of its own.
@MainActor @Observable
public final class ResultScreen: ScreenModel {
    public let text: String
    public let rows: RowList

    @ObservationIgnored private var isOpen = false

    init(_ text: String, source: ExploreSource) {
        self.text = text
        rows = source.rowList()
    }

    /// Called whenever the user sees the screen. Only the first call does something.
    public func load() async {
        guard !isOpen else { return }
        isOpen = true
        await rows.open(text, pageSize: 100)
    }

    func close() { rows.close() }
}
