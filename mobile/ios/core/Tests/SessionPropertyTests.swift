import Foundation
import PropertyBased
import ServiceRadarCore
import Testing

/// Random lives of a signed-in app against a server that applies the rotation rule.
@Suite struct SessionPropertyTests {
    enum Step: Sendable {
        case requests(Int)
        case wait(TimeInterval)
        case fault(FakeServer.Fault)
        case rejectAccessTokens
        case restartApp
        case lockStorage
        case unlockStorage
        case revokeGrant
    }

    // Repeated entries are more likely. Waits fall on both sides of the refresh
    // margin, the expiry and the server's 60 second window.
    static let steps: [Step] =
        [
            .requests(1), .requests(1), .requests(2), .requests(5), .requests(5),
            .wait(5), .wait(20), .wait(45), .wait(3550), .wait(3550), .wait(3601), .wait(3601),
            .rejectAccessTokens, .rejectAccessTokens, .restartApp, .restartApp,
            .lockStorage, .unlockStorage, .unlockStorage, .revokeGrant,
        ] + FakeServer.Fault.allCases.map(Step.fault) + [.fault(.responseLost), .fault(.responseLost)]

    @Test func onlyTheServerEndsASession() async {
        let step = Gen<Step?>.element(of: Self.steps).map { $0 ?? .requests(1) }
        await propertyCheck(count: 1000, input: step.array(of: 1...40)) { steps in
            let clock = TestClock()
            let store = MemoryStore()
            let server = FakeServer(clock: clock, store: store)
            try await server.signIn()
            let endpoints = try oauthEndpoints()
            func startApp() -> APIClient {
                let session = Session(endpoints: endpoints, transport: server, store: store, now: { clock.now })
                return APIClient(address: host01, transport: server, session: session)
            }
            var app = startApp()

            for step in steps {
                switch step {
                case .wait(let seconds): clock.advance(seconds)
                case .fault(let fault): await server.inject(fault)
                case .rejectAccessTokens: await server.rejectAccessTokens()
                case .restartApp: app = startApp()
                case .lockStorage: store.setAvailable(false)
                case .unlockStorage: store.setAvailable(true)
                case .revokeGrant: await server.revokeGrant()
                case .requests(let count):
                    let isHealthy = await !server.hasPendingFaults && store.isAvailable
                    let errors = await failures(of: count, app)
                    let endedByServer = await server.hasSaidInvalidGrant
                    #expect(endedByServer || !errors.contains(.sessionEnded))
                    #expect(!isHealthy || errors.allSatisfy { $0 == .sessionEnded })
                    #expect(endedByServer || store.tokens != nil)
                }
            }
            #expect(await server.violations == [])
        }
    }

    private func failures(of count: Int, _ app: APIClient) async -> [APIError] {
        await withTaskGroup(of: APIError?.self) { group in
            for _ in 0..<count {
                group.addTask {
                    do throws(APIError) {
                        _ = try await app.bootstrap()
                        return nil
                    } catch {
                        return error
                    }
                }
            }
            return await group.reduce(into: []) { errors, error in if let error { errors.append(error) } }
        }
    }
}
