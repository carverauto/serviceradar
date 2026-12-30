import Foundation
import PropertyBased
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

/// Random use of the app with several installations, while answers arrive late and in any order.
@MainActor @Suite struct AppModelPropertyTests {
    enum Step: Sendable {
        case connect(host: Int)
        case addInstallation
        case cancelAdding
        case open(Int)
        case remove(Int)
        case signIn(FakeBrowser.Answer)
        case signOut
        case refresh
        case retry
        case deliver(Int)
        case set(FakeNetwork.Condition, host: Int)
        case revoke(host: Int)
        case lockTokens
        case unlockTokens
    }

    nonisolated static let hosts = ["host01.example.com", "host02.example.com", "host03.example.com"]

    // Repeated entries are more likely.
    nonisolated static let steps: [Step] =
        [
            .addInstallation, .cancelAdding, .signIn(.approve), .signIn(.approve), .signIn(.approve), .signIn(.close),
            .signIn(.forge), .signOut, .refresh, .refresh, .retry, .retry, .lockTokens, .unlockTokens, .unlockTokens,
            .set(.offline, host: 0), .set(.apiLevel(2), host: 1), .set(.busy, host: 2),
            .deliver(0), .deliver(0), .deliver(0), .deliver(0), .deliver(1), .deliver(1), .deliver(2),
        ]
        + (0..<3).flatMap {
            [
                Step.connect(host: $0), .connect(host: $0), .open($0), .open($0), .remove($0), .revoke(host: $0),
                .set(.working, host: $0), .deliver(0), .deliver(0),
            ]
        }

    @Test func theScreenAlwaysBelongsToTheActiveInstallation() async {
        var reached = (ready: 0, removed: 0, ended: 0)
        let step = Gen<Step?>.element(of: Self.steps).map { $0 ?? .retry }
        await propertyCheck(count: 200, input: step.array(of: 10...80)) { steps in
            let device = AppFixture()
            device.app.start()
            device.network.isHolding = true
            for step in steps {
                let count = device.app.list.installations.count
                take(step, on: device)
                // The app does not wait for the next step, so some work is still under way.
                for _ in 0..<10 { await Task.yield() }
                check(device)
                if case .ready = device.app.state { reached.ready += 1 }
                if case .signIn(_, .sessionEnded) = device.app.state { reached.ended += 1 }
                if device.app.list.installations.count < count { reached.removed += 1 }
            }
            if try await finish(device) { reached.ended += 1 }
        }
        // The runs must reach the cases this test is about.
        #expect(reached.ready > 0 && reached.removed > 0 && reached.ended > 0)
    }

    private func take(_ step: Step, on device: AppFixture) {
        let app = device.app
        switch step {
        case .connect(let host):
            app.addInstallation()
            app.addressInput = Self.hosts[host]
            app.connect()
        case .addInstallation: app.addInstallation()
        case .cancelAdding: app.cancelAdding()
        case .open(let index): if let installation = installation(index, in: app) { app.open(installation) }
        case .remove(let index): if let installation = installation(index, in: app) { app.remove(installation) }
        case .signIn(let answer):
            device.browser.answer = answer
            app.signIn()
        case .signOut: app.signOut()
        case .refresh: app.refresh()
        case .retry: app.retry()
        case .deliver(let index): device.network.deliver(index)
        case .set(let condition, let host): device.network.set(condition, for: Self.hosts[host])
        case .revoke(let host): device.network.revokeAll(at: Self.hosts[host])
        case .lockTokens: device.storage.lock(.tokens)
        case .unlockTokens: device.storage.unlock()
        }
    }

    private func installation(_ index: Int, in app: AppModel) -> Installation? {
        app.list.installations.indices.contains(index) ? app.list.installations[index] : nil
    }

    private func check(_ device: AppFixture) {
        let app = device.app
        let saved = app.list.installations
        #expect(Set(saved.map(\.address)).count == saved.count)
        #expect((app.list.active == nil) == saved.isEmpty)
        if let shown = app.state.installation {
            if let known = app.list.installation(at: shown.address) {
                #expect(known.id == shown.id && shown.id == app.list.active?.id)
            } else {
                // A provisional ID can be displayed until sign-in finishes.
                #expect(!saved.contains { $0.id == shown.id })
            }
        }
        if case .ready(let installation, let bootstrap) = app.state {
            #expect(app.list.active?.id == installation.id)
            #expect(bootstrap.account.email == "operator@\(installation.name)")
        }
    }

    /// Everything works again and every answer arrives. The app must not be stuck, and must hold
    /// no tokens of an installation that is gone. Returns whether a session had been ended.
    private func finish(_ device: AppFixture) async throws -> Bool {
        var hasEnded = false
        for host in Self.hosts { device.network.set(.working, for: host) }
        device.storage.unlock()
        device.network.isHolding = false
        try await device.settle("stuck at \(device.app.state)")
        check(device)
        // Past the pause a busy server asked for.
        device.clock.advance(by: 60)

        for installation in device.app.list.installations {
            device.app.open(installation)
            try await device.settle("stuck at \(device.app.state)")
            switch device.app.state {
            case .ready(let shown, _): #expect(shown.id == installation.id)
            case .signIn(let shown, let notice):
                #expect(shown.id == installation.id)
                if notice == .sessionEnded { hasEnded = true }
            default: Issue.record("\(device.app.state) although everything works")
            }
            let isReady = if case .ready = device.app.state { true } else { false }
            #expect((device.storage.content.tokens[installation.id] != nil) == isReady)
            if isReady {
                device.network.revokeAll(at: installation.name)
                device.app.refresh()
                try await device.wait("the session goes on") {
                    if case .signIn(let shown, .sessionEnded) = device.app.state {
                        shown.id == installation.id
                    } else {
                        false
                    }
                }
                #expect(device.storage.content.tokens[installation.id] == nil)
                hasEnded = true
            }
        }
        let known = Set(device.app.list.installations.map(\.id))
        #expect(known.isSuperset(of: device.storage.content.tokens.keys))
        return hasEnded
    }
}
