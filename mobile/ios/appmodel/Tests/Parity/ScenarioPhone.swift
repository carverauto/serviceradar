import Foundation
import ServiceRadarAppModel
import ServiceRadarCore

/// The app on a device, used and read in the words of the scenarios.
@MainActor final class ScenarioPhone {
    private struct PlainDigest: SHA256Digest {
        func sha256(_ data: Data) -> Data { data.prefix(32) }
    }

    let server = ScenarioServer()
    private let browser = ScenarioBrowser()
    private let storage = MemoryStorage()
    private let user = PasscodeUser()
    private var app: AppModel

    init() {
        app = Self.launch(storage, server, browser, user)
        server.whileAnswering = { [unowned self] in user.leave(app, for: $0) }
    }

    private static func launch(
        _ storage: MemoryStorage, _ server: ScenarioServer, _ browser: ScenarioBrowser, _ user: PasscodeUser
    ) -> AppModel {
        let app = AppModel(
            storage: storage, transport: server, browser: browser, digest: PlainDigest(), deviceName: "Test phone",
            lock: user.lock(storage))
        app.lock.returned()
        return app
    }

    func perform(_ action: String, _ parameters: [String: JSONValue]) async throws {
        switch action {
        case "start": app.start()
        case "restart":
            app = Self.launch(storage, server, browser, user)
            app.start()
        case "connect":
            app.addressInput = try text(parameters["address"])
            app.connect()
        case "sign_in":
            browser.answer = try text(parameters["browser"])
            let away = try parameters["seconds"].map { try seconds($0) }
            browser.whileOpen = { [user, app] in if let away { user.leave(app, for: away ?? 0) } }
            app.signIn()
        case "retry": app.retry()
        case "refresh": app.refresh()
        case "lock_after":
            let delay = try seconds(parameters["seconds"])
            app.lock.change(to: try delay.map { try known(LockDelay(rawValue: $0)) })
        case "leave": user.leave(app, for: try known(try seconds(parameters["seconds"])))
        case "unlock": app.lock.unlock()
        case "sign_out": app.signOut()
        default: throw ScenarioError("unknown action \(action)")
        }
        try await settle()
    }

    /// What the app shows for one key of an `expect` step.
    func value(of key: String) throws -> JSONValue {
        switch key {
        case "screen": .string(screen)
        case "address": .string(app.addressInput)
        case "problem": problem.map(JSONValue.string) ?? .null
        case "notice": notice.map(JSONValue.string) ?? .null
        case "installations": .array(app.list.installations.map { .string($0.name) })
        case "locked": .bool(app.lock.isLocked)
        case "signed_in": .bool(!storage.content.tokens.isEmpty)
        case "sent": .array(server.takeSent())
        default: throw ScenarioError("unknown word \(key)")
        }
    }

    /// Nil for null.
    private func seconds(_ value: JSONValue?) throws -> Int? {
        switch value {
        case .integer(let seconds): Int(seconds)
        case .null: nil
        default: throw ScenarioError("not a number of seconds: \(String(describing: value))")
        }
    }

    private func known<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw ScenarioError("an unknown number of seconds") }
        return value
    }

    /// Waits until nothing has been under way for a while.
    private func settle() async throws {
        var quiet = 0
        for _ in 0..<10_000 where quiet < 20 {
            try await Task.sleep(for: .milliseconds(1))
            quiet = isAtRest ? quiet + 1 : 0
        }
        guard quiet == 20 else { throw ScenarioError("still busy on the screen \(screen)") }
    }

    private var isAtRest: Bool {
        // The app waits for the user.
        if app.lock.isLocked { return true }
        return switch app.state {
        case .connect, .signIn, .ready, .failed: true
        case .starting, .checking, .signingIn, .loading, .signingOut: false
        }
    }

    private var screen: String {
        switch app.state {
        case .starting: "starting"
        // The connect screen also shows why the check of an address failed.
        case .connect, .failed(_, during: .check): "connect"
        case .checking: "checking"
        case .signIn: "sign_in"
        case .signingIn: "signing_in"
        case .loading: "loading"
        case .ready: "ready"
        case .signingOut: "signing_out"
        case .failed: "failed"
        }
    }

    private var problem: String? {
        guard case .failed(let failure, _) = app.state else { return nil }
        return switch failure {
        case .notServiceRadar: "not_serviceradar"
        case .appTooOld: "app_too_old"
        case .serverTooOld: "server_too_old"
        case .signInUnavailable(.passiveProxy): "passive_proxy"
        case .signInUnavailable(.other): "sign_in_unavailable"
        case .offline: "offline"
        case .untrustedCertificate: "untrusted_certificate"
        case .serverUnavailable: "server_unavailable"
        case .notAllowed: "not_allowed"
        case .storageUnavailable: "storage_unavailable"
        case .savedListUnreadable: "saved_list_unreadable"
        case .unexpectedAnswer: "unexpected_answer"
        }
    }

    private var notice: String? {
        guard case .signIn(_, let notice?) = app.state else { return nil }
        return switch notice {
        case .sessionEnded: "session_ended"
        case .notAccepted: "not_accepted"
        case .noBrowser: "no_browser"
        }
    }
}
