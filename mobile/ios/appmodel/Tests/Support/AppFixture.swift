import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import Synchronization
import Testing

/// The user in front of the system browser.
@MainActor final class FakeBrowser: SignInBrowser {
    enum Answer: Sendable {
        case approve, close, deny
        /// The installation cannot go on with the sign-in.
        case fail
        /// An answer another app made up.
        case forge
        /// There is no browser that can open the page.
        case missing
    }
    struct Missing: Error {}

    var answer = Answer.approve
    /// What happens before the user does it.
    var whileOpen: @MainActor () -> Void = {}
    private(set) var opened: [URL] = []
    private let network: FakeNetwork

    init(network: FakeNetwork) { self.network = network }

    func open(_ url: URL) async throws -> String? {
        opened.append(url)
        whileOpen()
        let callback = "com.serviceradar.mobile:/oauth/callback"
        let state = parameter("state")
        switch answer {
        case .approve: return "\(callback)?code=\(network.consent(at: url.host() ?? ""))&state=\(state)"
        case .close: return nil
        case .deny: return "\(callback)?error=access_denied&state=\(state)"
        case .fail: return "\(callback)?error=server_error&state=\(state)"
        case .forge: return "\(callback)?code=x&state=y"
        case .missing: throw Missing()
        }
    }

    /// From the page opened last.
    func parameter(_ name: String) -> String {
        let query = opened.last.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return query.first { $0.name == name }?.value ?? ""
    }
}

/// The app on one device. `relaunch` starts it again with what the device has stored.
@MainActor final class AppFixture {
    struct PlainDigest: SHA256Digest {
        func sha256(_ data: Data) -> Data { data.prefix(32) }
    }

    final class Clock: Sendable {
        private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        var now: Date { time.withLock { $0 } }
        func advance(by seconds: TimeInterval) { time.withLock { $0 += seconds } }
        /// The same time for work that repeats, which looks at it all the time.
        var screenTime: ScreenTime {
            let start = (ContinuousClock.now, now)
            return ScreenTime(
                now: { start.0 + .seconds(self.now.timeIntervalSince(start.1)) },
                sleep: { _ in try await Task.sleep(for: .microseconds(100)) })
        }
    }

    let clock = Clock()
    let storage = MemoryStorage()
    let network: FakeNetwork
    private let transport: any HTTPTransport
    let browser: FakeBrowser
    let user = PasscodeUser()
    let backgroundTime = SystemTime()
    private(set) var app: AppModel

    /// `transport` is what is between the app and the network.
    init(network: FakeNetwork = FakeNetwork(), transport: (any HTTPTransport)? = nil) {
        self.network = network
        self.transport = transport ?? network
        browser = FakeBrowser(network: network)
        app = Self.launch(clock, storage, self.transport, browser, user, backgroundTime)
        app.lock.returned()
    }

    /// Only for an app that has nothing under way. The system can also start it before the user opens it.
    func relaunch(isOpened: Bool = true) {
        app = Self.launch(clock, storage, transport, browser, user, backgroundTime)
        if isOpened { app.lock.returned() }
    }

    private static func launch(
        _ clock: Clock, _ storage: MemoryStorage, _ transport: any HTTPTransport, _ browser: FakeBrowser,
        _ user: PasscodeUser, _ backgroundTime: SystemTime
    ) -> AppModel {
        AppModel(
            storage: storage, transport: transport, browser: browser, digest: PlainDigest(), deviceName: "Test phone",
            lock: user.lock(storage), backgroundTime: backgroundTime, now: { clock.now }, time: clock.screenTime)
    }

    /// Adds an installation and signs in to it.
    @discardableResult
    func signIn(to host: String) async throws -> Installation {
        if app.state == .starting { app.start() }
        app.addInstallation()
        app.addressInput = host
        app.connect()
        try await settle()
        app.signIn()
        try await settle()
        let installation = try shown(host)
        // As a screen of the app would leave it.
        storage.change { $0.data.insert(installation.id) }
        return installation
    }

    /// The installation whose content is on the screen, which must be this one's.
    @discardableResult
    func shown(_ host: String) throws -> Installation {
        guard case .ready(let installation, let bootstrap) = app.state else {
            Issue.record("not ready but \(app.state)")
            throw CancellationError()
        }
        #expect(installation.name == host)
        #expect(bootstrap.account.email == "operator@\(host)")
        #expect(app.list.active == installation)
        return installation
    }

    func settle(_ comment: Comment? = nil) async throws { try await wait(comment) { self.isAtRest } }

    func wait(_ comment: Comment? = nil, until condition: () -> Bool) async throws {
        for _ in 0..<50_000 where !condition() { try await Task.sleep(for: .microseconds(100)) }
        try #require(condition(), comment)
    }

    /// Long enough for an answer that must have no effect to have one.
    func letLateAnswersArrive() async throws { try await Task.sleep(for: .milliseconds(20)) }

    func keepMainActorUntilTokensAreSaved() {
        let end = ContinuousClock.now + .seconds(1)
        while storage.content.tokens.isEmpty, ContinuousClock.now < end {}
    }

    private var isAtRest: Bool {
        guard app.removing.isEmpty else { return false }
        return switch app.state {
        case .connect, .signIn, .ready, .failed: true
        case .starting, .checking, .signingIn, .loading, .signingOut: false
        }
    }
}
