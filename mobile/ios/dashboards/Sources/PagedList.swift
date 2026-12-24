import Foundation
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
/// Only the newest request counts: the one before it is cancelled and its answer is dropped.
/// A request goes on when the caller that waits for it is cancelled.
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
    /// When the first page came. The others belong to it.
    public private(set) var refreshedAt: Date?

    @ObservationIgnored private var load: Load?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var newestPart = Phase.loadingFirst
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    public var hasMore: Bool { pages.last?.next != nil }

    /// Shows another list, for example for a changed query. The old pages are gone at once.
    public func open(_ load: @escaping Load) async {
        self.load = load
        pages = []
        refreshedAt = nil
        await fetch(.loadingFirst)
    }

    /// Shows nothing until the next `open`.
    public func clear() {
        request?.cancel()
        load = nil
        pages = []
        refreshedAt = nil
        phase = .idle
    }

    /// Stops the request that is under way, and every later one. The pages stay.
    public func close() {
        request?.cancel()
        load = nil
    }

    /// Changes the pages that are here, for example after the user changed an entry.
    public func change(_ edit: (Page) -> Page) { pages = pages.map(edit) }

    /// Starts the same list again. The old pages stay until the new first page is here. Waits
    /// for the first page that is under way instead when there is one.
    public func refresh() async {
        if phase == .loadingFirst { await request?.value } else { await fetch(.loadingFirst) }
    }

    /// Does nothing while a request is under way or when the list is complete.
    public func loadMore() async {
        guard phase != .loadingFirst, phase != .loadingMore else { return }
        if pages.isEmpty { await fetch(.loadingFirst) } else if hasMore { await fetch(.loadingMore) }
    }

    /// Repeats the request that failed.
    public func retry() async {
        if case .failed = phase { await fetch(pages.isEmpty ? .loadingFirst : newestPart) }
    }

    private func fetch(_ part: Phase) async {
        guard let load else { return }
        request?.cancel()
        newestPart = part
        phase = part
        let cursor = part == .loadingFirst ? nil : pages.last?.next
        let request = Task {
            let answer: Result<Page, APIError>
            do throws(APIError) {
                answer = .success(try await load(cursor))
            } catch {
                answer = .failure(error)
            }
            // The answer can arrive although the request was cancelled.
            guard !Task.isCancelled else { return }
            switch answer {
            case .success(let page):
                pages = part == .loadingFirst ? [page] : pages + [page]
                if part == .loadingFirst { refreshedAt = now() }
                phase = .idle
            case .failure(let error):
                // The installation no longer has the place these rows came from.
                if error == .rejected(reason: "starrocks_required") {
                    pages = []
                    refreshedAt = nil
                }
                phase = .failed(error)
            }
        }
        self.request = request
        await request.value
    }
}
