import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarExplore

/// Home, the tab Alerts and the page of an alert, in the words of the scenarios.
extension ScenarioScreens {
    /// Returns whether it was a word about them.
    func performOnState(_ action: String, _ parameters: [String: JSONValue]) throws -> Bool {
        switch action {
        case "see_home":
            isHomeSeen = true
            tab = .home
        case "press": try press(try text(parameters["button"]))
        case "open_segment":
            let word = try text(parameters["segment"])
            let screen = try alerts()
            screen.segment = try found(AlertSegment(rawValue: word), word)
        case "open_alert":
            let title = try text(parameters["title"])
            let state = screens.board.state
            let alerts = (state.open?.alerts ?? []) + (state.home?.lastAlerts ?? [])
            let alert = try found(alerts.first { $0.title == title }, title)
            screens.openAlert(try found(alert.id, title), title: title, in: tab)
            isWholePageSeen = true
        default: return false
        }
        return true
    }

    private func press(_ title: String) throws {
        if screens.undo != nil, title == "Undo" { return screens.undoAcknowledge() }
        if screens.question != nil { return screens.answerQuestion(resolve: title == "Resolve anyway") }
        if case .alerts(let screen)? = shown {
            let button = try found(screen.overview(context)?.answer, title)
            guard title == button.title else { throw ScenarioError("no button \(title), but \(button.title)") }
            return screens.press(button, in: tab)
        }
        screens.press(try found(field().buttons.first { $0.title == title }, title), in: tab)
        isWholePageSeen = title == "Open"
    }

    private func field() throws -> HomeField {
        var cameras: (rows: [ExploreRow], hasMore: Bool)?
        if case .cameras(let screen)? = shown {
            let contents = screen.contents(installation: name, context)
            cameras = (contents.rows, contents.hasMore)
        }
        return HomeField(screens.board.state, name: name, cameras: cameras, context)
    }

    private func alerts() throws -> AlertsScreen {
        guard case .alerts(let screen)? = shown else { throw ScenarioError("Alerts is not open") }
        return screen
    }

    func page(of screen: AlertScreen) -> AlertPage? {
        screen.alert.value.map { AlertPage(Alert($0), screen.facts, me: screens.board.state.access.email, context) }
    }

    /// Nil for a key that is about something else.
    func stateValue(of key: String) throws -> JSONValue? {
        let state = screens.board.state
        switch key {
        case "badge": return word(state.badge(at: context.now))
        case "red_bar": return word(screens.redBar(on: tab, context)?.alert.title)
        case "field":
            let field = try field()
            return .object([
                "state": .string(field.situation.rawValue), "title": word(field.title), "detail": word(field.detail),
                "buttons": texts(field.buttons.map(\.title)),
            ])
        case "failure":
            return .array((HomeOutage(state, now: context.now)?.lines ?? []).map(describe))
        case "last_hours":
            return HourLine.last(state, context).map { lines in
                .array(
                    lines.map { line in
                        object(["time": context.point(line.at), "title": line.title, "detail": line.detail])
                    })
            } ?? .null
        case "devices_by_type":
            return .array(
                (DeviceTypes(state)?.lines ?? []).map { line in
                    .object(["name": .string(line.name), "count": .integer(Int64(line.count))])
                })
        case "others" where !isAlertShown: return texts(HomeOutage.others(state, context).map(\.text))
        case "segments", "counts", "band", "groups": return try alertsValue(of: key)
        case "more":
            guard case .alerts(let screen)? = shown else { return nil }
            return .bool(screen.overview(context)?.hasMore == true)
        case "confirm":
            return screens.question.map { question in
                .object([
                    "title": .string(question.title), "message": .string(question.message),
                    "buttons": texts(["Resolve anyway", "Keep it open"]),
                ])
            } ?? .null
        case "detail", "from", "lanes", "device", "site", "others", "logs", "history": return try pageValue(of: key)
        default: return nil
        }
    }

    private var isAlertShown: Bool { if case .alert? = shown { true } else { false } }

    private func alertsValue(of key: String) throws -> JSONValue? {
        let screen = try alerts()
        let view = try found(screen.overview(context), key)
        switch key {
        case "segments": return texts(AlertSegment.allCases.compactMap { view.titles[$0] })
        case "counts": return texts(view.counts.map { "\($0.word) \($0.count)" })
        case "band":
            return .array(view.band.map { ["title": $0.alert.title, "detail": $0.detail] }.map(object))
        default:
            return .array(
                (screen.segment == .snoozed ? view.snoozed : view.open).map { group in
                    .object(["title": .string(group.title), "rows": texts(group.alerts.map(\.title))])
                })
        }
    }

    private func pageValue(of key: String) throws -> JSONValue? {
        let screen = try alert()
        guard let page = page(of: screen) else { return .null }
        switch key {
        case "detail": return .string(page.detail)
        case "from": return word((screen.facts?.time.start).map(context.point))
        case "lanes": return .array(page.lanes.map { ["name": $0.name, "value": $0.value] }.map(object))
        case "device":
            return page.device.map { object(["title": $0.name, "detail": $0.detail(context)]) } ?? .null
        case "site": return word(page.site)
        case "others": return texts(page.others.map(\.title))
        case "logs": return texts(page.logs.map(\.text))
        default: return .array(page.history.map { ["time": context.point($0.at), "text": $0.text] }.map(object))
        }
    }

    private func describe(_ line: FailureLine) -> JSONValue {
        var fields: [String: JSONValue] = ["name": .string(line.name), "count": .integer(Int64(line.count))]
        if let whole = line.whole { fields["of"] = .integer(Int64(whole)) }
        let starts = line.starts(context)
        if !starts.isEmpty { fields["starts"] = texts(starts) }
        if line.isFirst { fields["first"] = .bool(true) }
        return .object(fields)
    }

    private func object(_ fields: [String: String]) -> JSONValue { .object(fields.mapValues(JSONValue.string)) }
    private func texts(_ items: [String]) -> JSONValue { .array(items.map(JSONValue.string)) }
    private func word(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
}
