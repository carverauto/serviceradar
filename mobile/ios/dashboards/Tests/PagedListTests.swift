import Foundation
import PropertyBased
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// Random use of a list on a slow network. The user keeps scrolling, refreshing and opening
/// other lists while answers are under way, and answers arrive late, in any order or not at all.
@MainActor @Suite struct PagedListTests {
    enum Step: Sendable {
        case loadMore, refresh, retry, open
        /// Answers one of the requests that wait, or fails it.
        case answer(Int)
        case fail(Int, APIError)
    }

    static let steps: [Step] =
        [.loadMore, .loadMore, .refresh, .retry, .open, .fail(0, .cancelled), .fail(1, .offline)]
        + (0..<4).flatMap { [.answer($0), .answer(0)] } + [.fail(0, .offline), .loadMore, .loadMore]

    @Test func noRowIsLostOrRepeated() async {
        var reached = (late: 0, failed: 0, complete: 0)
        let step = Gen<Step?>.element(of: Self.steps).map { $0 ?? .loadMore }
        // The rows on each page. A page can be empty.
        let sizes = Gen.int(in: 0...4).array(of: 1...7)
        await propertyCheck(count: 500, input: sizes, step.array(of: 0...40)) { sizes, steps in
            let screen = Screen(sizes: sizes)
            await screen.run(.open)
            for step in steps {
                let before = screen.list.pages.map(\.rows)
                let isNewest = await screen.run(step)
                let after = screen.list.pages.map(\.rows)

                #expect(after == Array(screen.server.pages.prefix(after.count)))
                #expect(screen.list.pages.allSatisfy { $0.list == screen.server.list })
                switch step {
                case .open: #expect(after.isEmpty)
                case .loadMore, .refresh, .retry: #expect(after == before)
                case .answer: if !isNewest { #expect(after == before) }
                case .fail(_, let error):
                    #expect(after == before)
                    if isNewest { #expect(screen.list.phase == .failed(error)) }
                    if isNewest { reached.failed += 1 }
                }
                if case .answer = step, !isNewest, screen.hadRequest { reached.late += 1 }
            }

            // On a network that works again, scrolling reaches every row.
            while !screen.server.waiting.isEmpty { await screen.run(.answer(0)) }
            while screen.list.pages.isEmpty || screen.list.hasMore {
                await screen.run(.loadMore)
                try #require(screen.server.waiting.count == 1)
                await screen.run(.answer(0))
            }
            #expect(screen.list.pages.map(\.rows) == screen.server.pages)
            await screen.run(.loadMore)
            #expect(screen.server.waiting.isEmpty)
            if sizes.count > 1 { reached.complete += 1 }
        }
        // The runs must reach the cases this test is about.
        #expect(reached.late > 0 && reached.failed > 0 && reached.complete > 0)
    }

    @Test func aRefreshDuringTheFirstLoadAsksOnlyOnce() async {
        let screen = Screen(sizes: [2, 2])
        #expect(!screen.list.hasMore)
        await screen.run(.open)
        #expect(!screen.list.hasMore)
        await screen.run(.refresh)
        #expect(screen.server.requests == 1)
        await screen.run(.answer(0))
        #expect(screen.list.pages.map(\.rows) == [[0, 1]] && screen.list.phase == .idle)
    }

    /// The system cancels a pull to refresh when the list changes on the screen.
    @Test func aRefreshGoesOnWhenItsCallerIsCancelled() async {
        let screen = Screen(sizes: [2, 2])
        for step in [.open, .answer(0)] as [Step] { await screen.run(step) }
        let caller = Task { await screen.list.refresh() }
        await screen.server.wait { screen.server.requests == 2 }
        caller.cancel()
        _ = screen.server.answer(0, failure: nil)
        await caller.value
        #expect(screen.list.pages.map(\.rows) == [[0, 1]] && screen.list.phase == .idle)
    }

    /// Unlike `loadMore`, which goes on after the pages that are there.
    @Test func retryRepeatsTheRequestThatFailed() async {
        let screen = Screen(sizes: [2, 2, 2])
        for step in [.open, .answer(0), .loadMore, .fail(0, .offline), .retry] as [Step] { await screen.run(step) }
        #expect(screen.server.waiting.map(\.page) == [1])
        for step in [.answer(0), .refresh, .fail(0, .offline), .retry] as [Step] { await screen.run(step) }
        #expect(screen.server.waiting.map(\.page) == [0])
        await screen.run(.answer(0))
        #expect(screen.list.pages.map(\.rows) == [[0, 1]])
        await screen.run(.retry)
        #expect(screen.server.waiting.isEmpty)
    }

    /// Which is what the user reads above the list.
    @Test func theRowsAreAsOldAsTheFirstPage() async {
        let screen = Screen(sizes: [2, 2])
        for step in [.open, .answer(0), .loadMore, .answer(0)] as [Step] { await screen.run(step) }
        #expect(screen.list.refreshedAt == Screen.time(ofAnswer: 1))
        for step in [.refresh, .fail(0, .offline)] as [Step] { await screen.run(step) }
        #expect(screen.list.refreshedAt == Screen.time(ofAnswer: 1))
        for step in [.refresh, .answer(0)] as [Step] { await screen.run(step) }
        #expect(screen.list.refreshedAt == Screen.time(ofAnswer: 4))
        await screen.run(.open)
        #expect(screen.list.refreshedAt == nil)
    }

    @Test func rowsOfAStoreThatIsGoneAreGone() async {
        let gone = APIError.rejected(reason: "starrocks_required")
        let screen = Screen(sizes: [2, 2])
        for step in [.open, .answer(0), .refresh, .fail(0, gone)] as [Step] { await screen.run(step) }
        #expect(screen.list.pages.isEmpty && screen.list.phase == .failed(gone))
        #expect(screen.list.refreshedAt == nil, "nothing is here that could be old")
        await screen.run(.retry)
        #expect(screen.server.waiting.map(\.page) == [0])
    }
}

private struct NumberPage: ResultPage {
    let list: Int
    let rows: [Int]
    let next: Int?
}

/// Lists of numbered rows, cut into the same pages.
@MainActor private final class SlowServer {
    typealias Answer = Result<NumberPage, APIError>

    let pages: [[Int]]
    /// The list that was opened last.
    var list = 0
    private(set) var requests = 0
    /// Also those that say why there is no page.
    private(set) var answers = 0
    /// Resumed when a request arrives or an action of the user ends.
    private var change: CheckedContinuation<Void, Never>?
    private(set) var waiting: [(request: Int, list: Int, page: Int, answer: CheckedContinuation<Answer, Never>)] = []

    init(sizes: [Int]) {
        var first = 0
        pages = sizes.map { size in
            defer { first += size }
            return Array(first..<(first + size))
        }
    }

    func page(_ page: Int?, of list: Int) async throws(APIError) -> NumberPage {
        requests += 1
        let request = requests
        return try await withCheckedContinuation {
            waiting.append((request, list, page ?? 0, $0))
            noteChange()
        }.get()
    }

    func noteChange() {
        change?.resume()
        change = nil
    }

    func wait(until isDone: () -> Bool) async {
        while !isDone() { await withCheckedContinuation { change = $0 } }
    }

    /// Returns the number of the request.
    func answer(_ index: Int, failure: APIError?) -> Int {
        answers += 1
        let held = waiting.remove(at: index)
        let next = held.page + 1 < pages.count ? held.page + 1 : nil
        let page = NumberPage(list: held.list, rows: pages[held.page], next: next)
        held.answer.resume(returning: failure.map(Result.failure) ?? .success(page))
        return held.request
    }
}

@MainActor private final class Screen {
    let server: SlowServer
    let list: PagedList<NumberPage>
    /// The last answer step had a request to answer.
    private(set) var hadRequest = false
    private var unfinished = 0

    init(sizes: [Int]) {
        let server = SlowServer(sizes: sizes)
        self.server = server
        list = PagedList(now: { MainActor.assumeIsolated { Self.time(ofAnswer: server.answers) } })
    }

    static func time(ofAnswer number: Int) -> Date { Date(timeIntervalSince1970: Double(number)) }

    /// Does one step and waits until its effects are there. For an answer, returns whether it
    /// was for the newest request.
    @discardableResult
    func run(_ step: PagedListTests.Step) async -> Bool {
        switch step {
        case .loadMore: await start { await $0.loadMore() }
        case .refresh where list.phase == .loadingFirst:
            // Waits for the request that is under way, so nothing shows that it has begun.
            Task { await list.refresh() }
            for _ in 0..<5 { await Task.yield() }
        case .refresh: await start { await $0.refresh() }
        case .retry: await start { await $0.retry() }
        case .open:
            server.list += 1
            let (server, number) = (server, server.list)
            await start {
                await $0.open { page async throws(APIError) in try await server.page(page, of: number) }
            }
        case .answer(let index): return await answer(index, failure: nil)
        case .fail(let index, let error): return await answer(index, failure: error)
        }
        return false
    }

    private func start(_ action: @escaping @MainActor (PagedList<NumberPage>) async -> Void) async {
        let (requests, before) = (server.requests, unfinished)
        unfinished += 1
        Task {
            await action(list)
            unfinished -= 1
            server.noteChange()
        }
        await server.wait { self.server.requests > requests || self.unfinished == before }
    }

    private func answer(_ index: Int, failure: APIError?) async -> Bool {
        hadRequest = !server.waiting.isEmpty
        guard hadRequest else { return false }
        let before = unfinished
        let request = server.answer(index % server.waiting.count, failure: failure)
        await server.wait { self.unfinished == before - 1 }
        return request == server.requests
    }
}
