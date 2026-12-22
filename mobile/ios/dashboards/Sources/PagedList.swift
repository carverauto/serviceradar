import Observation
import ServiceRadarCore

/// One answer of a list that the server sends in pages.
public protocol ResultPage: Sendable {
    associatedtype Cursor: Sendable

    /// Where the page after this one starts. Nil on the last page.
    var next: Cursor? { get }
}

/// A list that grows page by page while the user scrolls.
///
/// Only the newest request counts: the answer to one that was replaced is dropped.
@MainActor @Observable
public final class PagedList<Page: ResultPage> {
    /// Loads the page at a cursor, or the first page for nil.
    public typealias Load = @Sendable (Page.Cursor?) async throws(APIError) -> Page

    public enum Phase: Equatable, Sendable {
        case idle
        /// The first page is on its way. It replaces all pages there are.
        case loadingFirst
        case loadingMore
        /// The pages from before are still there. `retry` asks again.
        case failed(APIError)
    }

    public private(set) var pages: [Page] = []
    public private(set) var phase = Phase.idle

    @ObservationIgnored private var load: Load?
    @ObservationIgnored private var newestRequest = 0
    @ObservationIgnored private var newestPart = Phase.loadingFirst

    public init() {}

    public var hasMore: Bool { pages.isEmpty || pages.last?.next != nil }

    /// Shows another list, for example for a changed query. The old pages are gone at once.
    public func open(_ load: @escaping Load) async {
        self.load = load
        pages = []
        await fetch(.loadingFirst)
    }

    /// Starts the same list again. The old pages stay until the new first page is here. Does
    /// nothing while a first page is under way.
    public func refresh() async {
        guard phase != .loadingFirst else { return }
        await fetch(.loadingFirst)
    }

    /// Does nothing while a request is under way or when the list is complete.
    public func loadMore() async {
        guard hasMore, phase != .loadingFirst, phase != .loadingMore else { return }
        await fetch(pages.isEmpty ? .loadingFirst : .loadingMore)
    }

    /// Repeats the request that failed.
    public func retry() async {
        guard case .failed = phase else { return }
        await fetch(newestPart)
    }

    private func fetch(_ part: Phase) async {
        guard let load else { return }
        let before = part == .loadingFirst ? [] : pages
        newestRequest += 1
        let request = newestRequest
        newestPart = part
        phase = part
        do {
            let page = try await load(before.last?.next)
            guard request == newestRequest else { return }
            pages = before + [page]
            phase = .idle
        } catch {
            guard request == newestRequest else { return }
            phase = error == .cancelled ? .idle : .failed(error)
        }
    }
}
