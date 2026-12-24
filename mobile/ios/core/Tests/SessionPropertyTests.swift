import Foundation
import PropertyBased
import ServiceRadarCore
import Synchronization
import Testing

/// Random lives of an app on a slow network, against a server that applies the rotation
/// rule. Requests stay under way while later steps run.
@Suite struct SessionPropertyTests {
    enum Step: Sendable {
        case requests(Int)
        /// The user leaves a screen, which cancels its request.
        case leaveScreen
        case wait(TimeInterval)
        case fault(FakeServer.Fault)
        case rejectAccessTokens
        case restartApp
        case lockStorage
        case unlockStorage
        case revokeGrants
        case signIn(user: Int, requests: Int)
        case signOut
    }

    // Repeated entries are more likely. Waits fall on both sides of the refresh
    // margin, the expiry and the server's 60 second window.
    static let steps: [Step] =
        [
            .requests(1), .requests(1), .requests(2), .requests(5), .requests(5), .leaveScreen,
            .wait(5), .wait(20), .wait(45), .wait(3550), .wait(3550), .wait(3601), .wait(3601),
            .rejectAccessTokens, .rejectAccessTokens, .restartApp, .restartApp,
            .lockStorage, .unlockStorage, .unlockStorage, .revokeGrants,
            .signIn(user: 1, requests: 3), .signIn(user: 2, requests: 3), .signOut,
        ] + FakeServer.Fault.allCases.map(Step.fault) + [.fault(.responseLost), .fault(.responseLost)]

    @Test func onlyTheServerOrTheUserEndsASession() async {
        let reached = Reached()
        let step = Gen<Step?>.element(of: Self.steps).map { $0 ?? .requests(1) }
        await propertyCheck(count: 1000, input: step.array(of: 1...40)) { steps in
            try await live(steps, reached)
        }
        // The lives must reach the cases this test is about.
        #expect(reached.counts.withLock { $0.retries } > 0)
        #expect(reached.counts.withLock { $0.ended } > 0)
        #expect(reached.counts.withLock { $0.exchangesDuringARefresh } > 0)
    }

    private func live(_ steps: [Step], _ reached: Reached) async throws {
        let clock = TestClock()
        let store = MemoryStore()
        let server = FakeServer(clock: clock, store: store)
        /// The grant of the last sign-in, nil after a sign-out.
        var held: Int? = try await server.signIn()
        /// The user signed in or out, which ends the requests of the session before.
        var hasChangedSession = false
        await server.slowDownNetwork()
        var app = try await App(server: server, store: store, clock: clock)
        var requests: [Task<APIError?, Never>] = []

        for step in steps {
            switch step {
            case .requests(let count): requests += (0..<count).map { _ in app.request() }
            case .leaveScreen: requests.last?.cancel()
            case .wait(let seconds): clock.advance(seconds)
            case .fault(let fault): await server.inject(fault)
            case .rejectAccessTokens: await server.rejectAccessTokens()
            case .lockStorage: store.setAvailable(false)
            case .unlockStorage: store.setAvailable(true)
            case .revokeGrants: await server.revokeGrants()
            case .restartApp:
                app.process.stop()
                app = try await App(server: server, store: store, clock: clock)
            case .signIn(let user, let count):
                hasChangedSession = true
                let (grant, code) = try await server.consent(user: user)
                let signIn = app.start { session async throws(APIError) in try await session.signIn(with: code) }
                requests += (0..<count).map { _ in app.request() }
                switch await finish(signIn, on: server) {
                case nil: held = grant
                case .storageUnavailable?:
                    // The session keeps the new pair until it can be stored.
                    store.setAvailable(true)
                    #expect(try await app.session.isSignedIn())
                    held = grant
                case .offline?, .serverUnavailable?: break
                case .some(let error): Issue.record("a sign-in failed with \(error)")
                }
            case .signOut:
                hasChangedSession = true
                held = nil
                if let error = await finish(app.signOut(), on: server) {
                    #expect(error == .storageUnavailable && !store.isAvailable)
                    store.setAvailable(true)
                    #expect(await finish(app.signOut(), on: server) == nil)
                }
            }
            await server.advanceNetwork()
            for _ in 0..<5 { await Task.yield() }
        }

        // Everything works again, and no pause the server asked for is left.
        await server.clearFaults()
        store.setAvailable(true)
        var errors: [APIError] = []
        for request in requests { if let error = await finish(request, on: server) { errors.append(error) } }
        clock.advance(7)
        let last = await finish(app.request(), on: server)

        let ended = await server.endedGrants
        #expect(errors.allSatisfy(Self.canHappen), "\(errors)")
        #expect(hasChangedSession || !ended.isEmpty || !errors.contains(.sessionEnded))
        if let held, !ended.contains(held) {
            #expect(last == nil)
            #expect(await server.grant(of: store.tokens) == held)
        } else {
            #expect(last == .sessionEnded)
        }
        if held == nil { #expect(store.tokens == nil) }
        #expect(await server.violations == [])
        await reached.add(server)
    }

    private static func canHappen(_ error: APIError) -> Bool {
        switch error {
        case .offline, .cancelled, .serverUnavailable, .storageUnavailable, .sessionEnded: true
        // Both access tokens were rejected while the request was under way.
        case .unexpected(status: 401): true
        default: false
        }
    }

    /// Waits for a task while the network moves on.
    private func finish(_ task: Task<APIError?, Never>, on server: FakeServer) async -> APIError? {
        let network = Task {
            while !Task.isCancelled {
                await server.advanceNetwork()
                await Task.yield()
            }
        }
        defer { network.cancel() }
        return await task.value
    }
}

private struct App {
    let process: AppProcess
    let session: Session
    private let client: APIClient

    init(server: FakeServer, store: MemoryStore, clock: TestClock) async throws {
        process = await AppProcess(server: server, store: store)
        session = Session(endpoints: try oauthEndpoints(), transport: process, store: process, now: { clock.now })
        client = APIClient(address: host01, transport: process, session: session)
    }

    /// The task's value is the error, or nil.
    func request() -> Task<APIError?, Never> {
        start { [client] _ async throws(APIError) in _ = try await client.bootstrap() }
    }

    func signOut() -> Task<APIError?, Never> {
        start { session async throws(APIError) in try await session.signOut() }
    }

    func start(_ work: @escaping @Sendable (Session) async throws(APIError) -> Void) -> Task<APIError?, Never> {
        Task { [session] in
            do throws(APIError) {
                try await work(session)
                return nil
            } catch {
                return error
            }
        }
    }
}

private final class Reached: Sendable {
    let counts = Mutex((retries: 0, ended: 0, exchangesDuringARefresh: 0))

    func add(_ server: FakeServer) async {
        let retries = await server.retriesAccepted
        let ended = await server.endedGrants.count
        let exchanges = await server.exchangesDuringARefresh
        counts.withLock {
            $0.retries += retries
            $0.ended += ended
            $0.exchangesDuringARefresh += exchanges
        }
    }
}
