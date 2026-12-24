import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards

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
    private var folder: PagedList<FolderPage>?
    private var dashboardScreen: DashboardScreen?
    private var dashboard: OpenDashboard? { dashboardScreen?.open }
    /// Of the installation that is open.
    private var explore: (screens: Screens, scenario: ScenarioScreens)?

    init() {
        app = Self.launch(storage, server, browser, user)
        server.whileAnswering = { [unowned self] in user.leave(app, for: $0) }
    }

    private static func launch(
        _ storage: MemoryStorage, _ server: ScenarioServer, _ browser: ScenarioBrowser, _ user: PasscodeUser
    ) -> AppModel {
        let app = AppModel(
            storage: storage, transport: server, browser: browser, digest: PlainDigest(), deviceName: "Test phone",
            lock: user.lock(storage), backgroundTime: SystemTime())
        app.lock.returned()
        return app
    }

    func perform(_ action: String, _ parameters: [String: JSONValue]) async throws {
        switch action {
        case "start": app.start()
        case "restart":
            forgetScreens()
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
        case "sign_out":
            forgetScreens()
            app.signOut()
        case "open_folder":
            let (id, screens) = (try text(parameters["folder"]), try signedIn())
            screens.openFolder(id, title: id, in: .dashboards)
            guard case .folder(let screen)? = screens.path(of: .dashboards).last else {
                throw ScenarioError("the folder is not shown")
            }
            folder = screen.list
            await screen.load()
        case "load_more":
            if let folder { await folder.loadMore() } else { try await screens().loadMore() }
        case "open_dashboard":
            let screens = try signedIn()
            screens.open(
                try entry(try text(parameters["dashboard"]), in: try text(parameters["folder"])), in: .dashboards)
            guard case .dashboard(let screen)? = screens.path(of: .dashboards).last else {
                throw ScenarioError("the dashboard is not shown")
            }
            dashboardScreen = screen
            screen.load()
            try await settle()
            await (try shown(dashboard)).reload()
        case "set_variable":
            try shown(dashboard).setVariable(try text(parameters["name"]), to: try text(parameters["value"]))
        default: try await screens().perform(action, parameters)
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
        case "pages":
            .array(try shown(folder).pages.map { page in .array(page.dashboards.map { .string($0.title) }) })
        case "more" where folder != nil: .bool(try shown(folder).hasMore)
        case "variables": .object(try shown(dashboard).inputs.variables.mapValues(JSONValue.string))
        case "panels": .object(try shown(dashboard).states.mapValues(describe))
        default: try shown(screens().value(of: key))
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

    private func screens() throws -> ScenarioScreens {
        guard case .ready(let installation, _) = app.state, let screens = app.screens else {
            throw ScenarioError("not signed in")
        }
        if let explore, explore.screens === screens { return explore.scenario }
        explore?.scenario.leave()
        let scenario = ScenarioScreens(screens, installation: installation.name)
        explore = (screens, scenario)
        return scenario
    }

    private func shown<Model>(_ model: Model?) throws -> Model {
        guard let model else { throw ScenarioError("unknown word, or nothing of this kind is open") }
        return model
    }

    /// The screens of the installation the user is signed in to.
    private func signedIn() throws -> Screens {
        guard let screens = app.screens else { throw ScenarioError("not signed in") }
        return screens
    }

    /// The entry of a dashboard that the user taps in a folder.
    private func entry(_ id: String, in folder: String) throws -> DashboardEntry {
        let entry: JSONValue = .object([
            "type": .string("authored"), "id": .string(id), "title": .string(id), "description": .null,
            "favorite": .bool(false), "template": .bool(true), "folder_id": .string(folder), "path": .array([]),
            "web_path": .string("/dashboards/\(id)"),
        ])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(DashboardEntry.self, from: JSONEncoder().encode(entry))
    }

    /// What the user had open belongs to the app before.
    private func forgetScreens() {
        folder = nil
        dashboardScreen = nil
        explore?.scenario.leave()
        explore = nil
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
        guard folder?.phase != .loadingFirst, folder?.phase != .loadingMore else { return false }
        if let screen = dashboardScreen, screen.open == nil, screen.failure == nil { return false }
        guard app.screens == nil || explore?.scenario.isAtRest != false else { return false }
        guard dashboard?.states.values.contains(where: \.isLoading) != true else { return false }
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

    private func describe(_ panel: OpenDashboard.PanelState) -> JSONValue {
        if let failure = panel.failure { return .object(["failure": .string("\(failure)")]) }
        if let error = panel.result?.error {
            return .object(["error": .string(error.code.rawValue), "message": .string(error.message)])
        }
        if case .map(let map) = panel.result?.data {
            let formats = Formats(timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US_POSIX"))
            let notes = PanelView(panel, formats) { "\($0)" }.notes.map(JSONValue.string)
            return .object(["layers": .array(map.layers.map { .string($0.id) }), "notes": .array(notes)])
        }
        guard case .value(let value) = panel.result?.data else { return .null }
        return .object(["text": .string(value.text)])
    }
}
