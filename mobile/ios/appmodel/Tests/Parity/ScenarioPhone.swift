import Foundation
import ServiceRadarAppModel
import ServiceRadarCameras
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
    private let clock = ManualClock()
    private let media = ScenarioMedia()
    private var app: AppModel
    private var folder: PagedList<FolderPage>?
    private var dashboard: OpenDashboard?
    /// Of the installation that is open.
    private var explore: (screens: Screens, scenario: ScenarioScreens)?

    init() {
        app = Self.launch(storage, server, browser, user, media, clock)
        server.whileAnswering = { [unowned self] in leave(for: $0) }
        server.onPlaylist = { [media] in media.lengths[$0] = $1 }
    }

    private static func launch(
        _ storage: MemoryStorage, _ server: ScenarioServer, _ browser: ScenarioBrowser, _ user: PasscodeUser,
        _ media: ScenarioMedia, _ clock: ManualClock
    ) -> AppModel {
        let app = AppModel(
            storage: storage, transport: server, browser: browser, digest: PlainDigest(), deviceName: "Test phone",
            media: media.media, lock: user.lock(storage), now: { ScenarioScreens.start + clock.now / .seconds(1) },
            time: clock.screenTime, random: { 0 })
        app.lock.returned()
        return app
    }

    func perform(_ action: String, _ parameters: [String: JSONValue]) async throws {
        switch action {
        case "start": app.start()
        case "restart":
            app = Self.launch(storage, server, browser, user, media, clock)
            app.start()
        case "connect":
            app.addressInput = try text(parameters["address"])
            app.connect()
        case "sign_in":
            browser.answer = try text(parameters["browser"])
            let away = try parameters["seconds"].map { try seconds($0) }
            browser.whileOpen = { [unowned self] in if let away { leave(for: away ?? 0) } }
            app.signIn()
        case "retry":
            if case .failed = app.state { app.retry() } else { try await screens().perform(action, parameters) }
        case "wait": try await wait(for: try duration(parameters["seconds"]))
        case "answer": server.answer(try text(parameters["request"]))
        case "first_frame": try shown(media.connection).happen(.firstFrame)
        case "connection_fails": try shown(media.connection).happen(.failed)
        case "network_change": app.networkChanged(isMetered: parameters["metered"] == .bool(true))
        case "picture_in_picture": app.pictureInPictureChanged(isActive: parameters["active"] == .bool(true))
        case "play_for":
            try shown(media.player).play(for: try duration(parameters["seconds"]) / .seconds(1))
            try screens().recordings().follow()
        case "player_fails":
            guard parameters["status"] == .integer(403) else { throw ScenarioError("an unknown status") }
            try shown(media.player).fail(.refused)
        case "refresh": app.refresh()
        case "lock_after":
            let delay = try seconds(parameters["seconds"])
            app.lock.change(to: try delay.map { try known(LockDelay(rawValue: $0)) })
        case "leave": leave(for: try known(try seconds(parameters["seconds"])))
        case "unlock": app.lock.unlock()
        case "sign_out": app.signOut()
        case "open_folder":
            let (id, api) = (try text(parameters["folder"]), try dashboards())
            let list = PagedList<FolderPage>()
            folder = list
            await list.open { page async throws(APIError) in try await api.folder(id, page: page ?? 0) }
        case "load_more":
            if let folder { await folder.loadMore() } else { try await screens().loadMore() }
        case "open_dashboard":
            let api = try dashboards()
            let found = try await api.dashboard(
                try text(parameters["dashboard"]), folder: try text(parameters["folder"]))
            let opened = OpenDashboard(found, api: api)
            dashboard = opened
            await opened.reload()
        case "set_variable":
            try shown(dashboard).setVariable(try text(parameters["name"]), to: try text(parameters["value"]))
        default: try await screens().perform(action, parameters)
        }
        try await settle()
        explore?.scenario.forgetOldTiles()
    }

    /// The time passes for the lock and for the screens.
    private func leave(for seconds: Int) {
        user.leave(app, for: seconds) { clock.move(to: clock.now + .seconds(seconds)) }
    }

    /// Everybody who sleeps wakes up at their own time.
    private func wait(for duration: Duration) async throws {
        let end = clock.now + duration
        while let next = clock.nextEnd, next <= end {
            clock.move(to: next)
            try await settle()
        }
        clock.move(to: end)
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
        case "tabs":
            if case .ready(_, let bootstrap) = app.state {
                .array(AppTab.visible(for: bootstrap).map { .string($0.title) })
            } else {
                throw ScenarioError("not signed in")
            }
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

    private func duration(_ value: JSONValue?) throws -> Duration {
        switch value {
        case .integer(let seconds): .seconds(seconds)
        case .number(let seconds): .seconds(seconds)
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
        let scenario = ScenarioScreens(screens, installation: installation.name, clock: clock) { [server] in
            server.isHolding
        }
        explore = (screens, scenario)
        return scenario
    }

    private func shown<Model>(_ model: Model?) throws -> Model {
        guard let model else { throw ScenarioError("unknown word, or nothing of this kind is open") }
        return model
    }

    /// The dashboards of the installation the user is signed in to.
    private func dashboards() throws -> DashboardsAPI {
        guard case .ready(let installation, _) = app.state else { throw ScenarioError("not signed in") }
        let discovery = try Discovery(
            document: Data(contentsOf: contract("discovery.json")), address: installation.address)
        guard case .available(let endpoints) = discovery.signIn else { throw ScenarioError("no sign-in") }
        let session = Session(
            endpoints: endpoints, transport: server, store: storage.tokens(for: installation.id),
            now: { [clock] in ScenarioScreens.start + clock.now / .seconds(1) })
        return DashboardsAPI(client: APIClient(address: installation.address, transport: server, session: session))
    }

    /// Waits until nothing has been under way for so many turns. An answer passes through several tasks before
    /// somebody sleeps again.
    private func settle() async throws {
        let turns = 20
        var quiet = 0
        for _ in 0..<10_000 where quiet < turns {
            try await Task.sleep(for: .milliseconds(1))
            quiet = isAtRest ? quiet + 1 : 0
        }
        guard quiet == turns else { throw ScenarioError("still busy on the screen \(screen)") }
    }

    private var isAtRest: Bool {
        // The app waits for the user.
        if app.lock.isLocked { return true }
        guard server.unanswered == 0 else { return false }
        guard folder?.phase != .loadingFirst, folder?.phase != .loadingMore else { return false }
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
        guard case .value(let value) = panel.result?.data else { return .null }
        return .object(["text": .string(value.text)])
    }
}
