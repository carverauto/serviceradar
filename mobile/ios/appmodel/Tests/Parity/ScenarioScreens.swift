import Foundation
import ServiceRadarAppModel
import ServiceRadarCameras
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The devices, observability data, alerts and cameras of the signed-in user, in the words of the scenarios.
@MainActor final class ScenarioScreens {
    let screens: Screens
    let name: String
    private let clock: ManualClock
    /// An answer waits for a step of the scenario.
    private let isHolding: () -> Bool
    var tab = AppTab.home
    /// The user has seen Home, or the whole page of an alert.
    var isHomeSeen = false
    var isWholePageSeen = false
    /// The rows whose tiles are in sight, and all rows that were there then.
    var tiles: (seen: [ExploreRow], rows: [String]) = ([], [])
    /// Where the phone is.
    var zone = TimeZone.gmt
    /// The work of the screen that is shown, until another one is.
    private var visible: (screen: Screen, isWhole: Bool, work: Task<Void, Never>)?

    init(
        _ screens: Screens, installation name: String, clock: ManualClock, isHolding: @escaping () -> Bool
    ) {
        self.screens = screens
        self.name = name
        self.clock = clock
        self.isHolding = isHolding
    }

    func leave() {
        visible?.work.cancel()
        visible = nil
    }

    nonisolated static let start = Date(timeIntervalSince1970: 1_781_265_600)

    var context: RowContext {
        RowContext(
            formats: Formats(timeZone: .gmt, locale: Locale(identifier: "en_GB")),
            now: Self.start + clock.now / .seconds(1))
    }
    var shown: Screen? { screens.path(of: tab).last ?? screens.first(of: tab) }

    func perform(_ action: String, _ parameters: [String: JSONValue]) async throws {
        switch action {
        case "open_tab":
            let word = try text(parameters["tab"])
            // The words of the scenarios that are older than Explore.
            let name = ["observe", "dashboards"].contains(word) ? "explore" : word
            tab = try found(AppTab.allCases.first { "\($0)" == name }, word)
        case "open_list":
            let word = try text(parameters["list"])
            screens.openList(try found(ExploreList(rawValue: word), word), in: tab)
        case "search":
            let (list, text) = (try self.list(), try text(parameters["text"]))
            list.searchText = text
            while list.search != text { try await Task.sleep(for: .milliseconds(10)) }
        case "choose": try list().choose(try text(parameters["choice"]), in: try text(parameters["group"]))
        case "edit_query":
            screens.openEditor(try list().text, in: tab)
            guard case .editor(let editor)? = shown else { throw ScenarioError("no editor") }
            editor.text = try text(parameters["text"])
            screens.run(editor, in: tab)
        case "pull" where board(shown) != nil:
            if let (board, part) = board(shown) { Task { await board.refresh(part) } }
        case "pull":
            let rows = try list().rows
            // Not awaited: a locked app gets the answer only after a later step.
            Task { await rows.refresh() }
        case "open_row":
            guard case .integer(let index)? = parameters["index"] else { throw ScenarioError("no index") }
            let list = try list()
            let row = list.contents(installation: name, context).rows[Int(index)]
            if let list = list as? ListScreen {
                screens.open(row, of: list.list, in: tab)
            } else {
                screens.openCamera(row, in: tab)
            }
        case "open_link":
            let (type, id) = (try text(parameters["type"]), try text(parameters["id"]))
            let links = [MapLink.device(id: id), .alert(id: id), .dashboard(.authored, id: id)]
            let link = try found(links.first { "\($0)".hasPrefix(type) }, type)
            guard screens.access.canOpen(link) else { throw ScenarioError("no link to \(type)") }
            screens.open(link, title: try text(parameters["title"]), in: tab)
        case "alert_action": try change(try text(parameters["action"]), parameters["duration"])
        case "save_query":
            let answer = screens.savedQueries.save(try list().text, as: try text(parameters["name"]))
            guard answer == .saved else { throw ScenarioError("not saved: \(answer)") }
        case "open_saved_query":
            let name = try text(parameters["name"])
            screens.openQuery(try found(screens.savedQueries.queries?.named(name), name).text, in: tab)
        default:
            guard try performOnState(action, parameters) || performOnCameras(action, parameters) else {
                throw ScenarioError("unknown action \(action)")
            }
        }
        look()
    }

    /// The part of the state that a screen shows.
    private func board(_ screen: Screen?) -> (StateBoard, StateBoard.Part)? {
        switch screen {
        case .state(let board): (board, .home)
        case .alerts(let screen): (screen.board, .alerts)
        default: nil
        }
    }

    private func change(_ word: String, _ duration: JSONValue?) throws {
        let screen = try alert()
        if word == "resolve" { return screens.resolve(screen.id, title: screen.title) }
        let action: AlertAction =
            switch word {
            case "acknowledge": .acknowledge
            case "snooze":
                .snooze(try found(SnoozeTime(rawValue: try text(duration)), "\(String(describing: duration))"))
            case "unsnooze": .unsnooze
            default: throw ScenarioError("unknown alert action \(word)")
            }
        screens.changeAlert(screen.id, title: screen.title, action)
    }

    /// Does what the app does while the user sees a screen.
    private func look() {
        guard let shown, shown != visible?.screen || isWholePageSeen else { return }
        if tab == .home, screens.path(of: .home).isEmpty, !isHomeSeen { return }
        let isWhole = isWholePageSeen
        isWholePageSeen = false
        leave()
        visible = (
            shown, isWhole,
            Task {
                switch shown {
                case .list(let screen): await screen.keepFresh()
                case .device(let screen):
                    for part in sections(of: screen).map(\.part) { part.show() }
                    await screen.keepFresh()
                case .state(let board): await board.keepFresh(.home)
                case .alerts(let screen): await screen.board.keepFresh(.alerts)
                case .alert(let screen):
                    async let alert: Void = screen.keepFresh()
                    if isWhole {
                        while screen.alert.value == nil, !Task.isCancelled { await Task.yield() }
                        await screen.keepFactsFresh(screens.access)
                    }
                    await alert
                case .result(let screen): await screen.load()
                case .cameras(let screen): await screen.keepFresh()
                case .camera(let screen):
                    screen.live?.tile = PixelSize(width: 1280, height: 720)
                    await screen.keepOpen()
                default: break
                }
            }
        )
    }

    /// The sections that ask the server, by what stands above them.
    private func sections(of screen: DeviceScreen) -> [(title: String, part: Part<[SRQLRow]>)] {
        DeviceSection.visible(for: screens.access).flatMap { section -> [(String, Part<[SRQLRow]>)] in
            switch section {
            case .availability: [(section.title, screen.availability)]
            case .alerts: [(section.title, screen.alerts)]
            case .usage: UsageChart.allCases.map { ($0.title, screen.usage($0)) }
            case .interfaces: [(section.title, screen.interfaces)]
            case .cameras: [(section.title, screen.cameras)]
            case .links: []
            }
        }
    }

    var isAtRest: Bool {
        guard screens.changingAlerts.isEmpty, !screens.board.isAsking || isHolding() else { return false }
        return switch shown {
        case .list(let screen): screen.rows.results.phase.isAtRest
        case .result(let screen): screen.rows.results.phase.isAtRest
        case .device(let screen):
            screen.identity.state != .loading && !sections(of: screen).contains { $0.part.state == .loading }
        case .alert(let screen):
            isHolding()
                || screen.alert.state != .loading && !screen.isLoadingFacts
                    && (visible?.isWhole != true || screen.facts != nil)
        case .cameras(let screen): screen.rows.results.phase.isAtRest
        case .camera(let screen):
            screen.part != .recordings
                || screen.recordings?.isLoading != true
                    && screen.recordings?.timeline.state != .loading
        default: true
        }
    }

    /// Nil for a key that is about something else.
    func value(of key: String) throws -> JSONValue? {
        if let value = try cameraValue(of: key) { return value }
        if let value = try stateValue(of: key) { return value }
        switch key {
        case "menu": return .array(ObserveItem.menu(for: screens.access).map { .string(describe($0)) })
        case "query": return .string(try list().text)
        case "custom": return .bool(try list().search == nil)
        case "rows":
            return .array(try list().contents(installation: name, context).rows.map { .string($0.row.title) })
        case "more": return .bool(try list().rows.results.hasMore)
        case "sections":
            guard case .device(let screen)? = shown else { throw ScenarioError("no device is shown") }
            return .object(
                Dictionary(uniqueKeysWithValues: sections(of: screen).map { ($0.title, .string(word($0.part.state))) }))
        case "title":
            if case .device(let screen)? = shown {
                return .string(
                    screen.identity.value.map { DeviceView($0, uid: screen.uid, context).title } ?? screen.title)
            }
            let screen = try alert()
            return .string(page(of: screen)?.title ?? screen.title)
        case "actions":
            let row = try alert().alert.value ?? [:]
            guard screens.access.canChangeAlerts else { return .array([]) }
            return .array(Alert(row).actions(now: context.now).map { .string($0.label) })
        case "message":
            if case .alert(let screen)? = shown {
                return screen.result.map { .string($0.message(installation: name, context)) } ?? .null
            }
            return try list().contents(installation: name, context).message.map(JSONValue.string) ?? .null
        case "saved_queries":
            screens.savedQueries.load()
            return .array((screens.savedQueries.queries?.all ?? []).map { .string($0.name) })
        default: return nil
        }
    }

    func loadMore() async throws { await (try list()).rows.results.loadMore() }

    private func describe(_ item: ObserveItem) -> String {
        guard case .list(let list) = item, case .unavailable(let reason) = screens.access.access(to: list) else {
            return item.title
        }
        return "\(item.title): \(reason)"
    }

    private func word(_ state: PartState<[SRQLRow]>) -> String {
        switch state {
        case .loading: "loading"
        case .shown: "shown"
        case .empty: "empty"
        case .failed: "failed"
        }
    }

    private func list() throws -> any ScenarioList {
        switch shown {
        case .list(let screen): return screen
        case .cameras(let screen): return screen
        default: throw ScenarioError("no list is shown")
        }
    }

    func alert() throws -> AlertScreen {
        guard case .alert(let screen)? = shown else { throw ScenarioError("no alert is shown") }
        return screen
    }

    func found<Value>(_ value: Value?, _ word: String) throws -> Value {
        guard let value else { throw ScenarioError("unknown word \(word)") }
        return value
    }
}

extension PagedList.Phase {
    fileprivate var isAtRest: Bool {
        switch self {
        case .loadingFirst, .loadingMore: false
        default: true
        }
    }
}
