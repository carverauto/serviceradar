import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The ways to devices, observability data, alerts and cameras. A second open of what is already on top does nothing.
extension Screens {
    /// `title` is what to show until the device is here.
    public func openDevice(_ uid: String, title: String, in tab: AppTab) {
        if case .device(let shown)? = paths[tab]?.last, shown.uid == uid { return }
        push(.device(DeviceScreen(uid, title: title, source: source)), tab)
    }

    public func openAlert(_ id: String, title: String, in tab: AppTab) {
        if case .alert(let shown)? = paths[tab]?.last, shown.id == id { return }
        push(.alert(AlertScreen(id, title: title, source: source)), tab)
    }

    /// Opens a list with a query, or with what it starts with.
    public func openList(_ list: ExploreList, text: String? = nil, in tab: AppTab) {
        let text = text ?? ExploreQuery(list).text
        if case .list(let shown)? = paths[tab]?.last, shown.list == list, shown.text == text { return }
        push(.list(ListScreen(list, text: text, source: source)), tab)
    }

    /// Opens what a row of a list is about.
    public func open(_ row: ExploreRow, of list: ExploreList, in tab: AppTab) {
        switch list {
        case .devices: if let uid = row.key { openDevice(uid, title: row.row.title, in: tab) }
        case .alerts: if let id = row.key { openAlert(id, title: row.row.title, in: tab) }
        case .traces: if let id = row.key { openTrace(id, summary: row.source, in: tab) }
        case .logs, .events, .metrics, .flows:
            if case .record(let shown)? = paths[tab]?.last, shown.list == list, shown.row == row.source { return }
            push(.record(RecordScreen(list, row: row.source)), tab)
        }
    }

    public func openTrace(_ id: String, summary: SRQLRow? = nil, in tab: AppTab) {
        if case .trace(let shown)? = paths[tab]?.last, shown.id == id { return }
        push(.trace(TraceScreen(id, summary: summary, source: source)), tab)
    }

    public func openInterfaces(of uid: String, in tab: AppTab) {
        if case .interfaces? = paths[tab]?.last { return }
        push(.interfaces(InterfacesScreen(uid, source: source)), tab)
    }

    public func openInterface(_ row: SRQLRow, of uid: String, in tab: AppTab) {
        if case .interface? = paths[tab]?.last { return }
        push(.interface(InterfaceScreen(uid, row: row, source: source)), tab)
    }

    /// Opens a row of a list of cameras, or of the cameras of a device.
    public func openCamera(_ row: ExploreRow, in tab: AppTab) {
        guard access.cameras.canOpen, let id = row.key else { return }
        if case .camera(let shown)? = paths[tab]?.last, shown.id == id { return }
        push(.camera(CameraScreen(id, row: row.row, access: access.cameras, source: cameras)), tab)
    }

    // MARK: Queries

    /// Opens the editor with a query, or with the start of one. Goes back to the editor that the answer on
    /// top came from when it still has this text.
    public func openEditor(_ text: String = EditorScreen.start, in tab: AppTab) {
        let path = paths[tab, default: []]
        for (place, screen) in path.enumerated().suffix(2) {
            guard case .editor(let editor) = screen, editor.text == text else { continue }
            paths[tab]?.removeSubrange((place + 1)...)
            return
        }
        push(.editor(EditorScreen(text, source: source)), tab)
    }

    /// Shows the rows of a query, or the editor when it is none yet.
    public func openQuery(_ text: String, in tab: AppTab) {
        switch EditorScreen.place(for: text) {
        case .list(let list): openList(list, text: text, in: tab)
        case .result:
            if case .result(let shown)? = paths[tab]?.last, shown.text == text { return }
            push(.result(ResultScreen(text, source: source)), tab)
        case nil: openEditor(text, in: tab)
        }
    }

    /// Opens what a row of a map leads to. `title` is what to show until it is here.
    public func open(_ link: MapLink, title: String, in tab: AppTab) {
        switch link {
        case .device(let id): openDevice(id, title: title, in: tab)
        case .alert(let id): openAlert(id, title: title, in: tab)
        case .dashboard(let type, let id): openDashboard(type, id: id, title: title, in: tab)
        }
    }

    public func openSavedQueries(in tab: AppTab) {
        if case .savedQueries? = paths[tab]?.last { return }
        push(.savedQueries, tab)
    }

    /// Shows the answer to the query of the editor on top. It takes the place of the list that the editor
    /// was opened from.
    public func run(_ editor: EditorScreen, in tab: AppTab) {
        guard paths[tab]?.last == .editor(editor), let place = editor.place() else { return }
        guard case .list(let list) = place else {
            return push(.result(ResultScreen(editor.text, source: source)), tab)
        }
        let before = paths[tab]?.dropLast().last
        if case .list(let shown)? = before, shown.list == list {
            paths[tab]?.removeLast()
            return shown.show(editor.text)
        }
        // The first screen of a tab stays.
        if case .list? = before, path(of: tab).count > 1 { paths[tab]?.removeLast(2) }
        push(.list(ListScreen(list, text: editor.text, source: source)), tab)
    }

    private func push(_ screen: Screen, _ tab: AppTab) { paths[tab]?.append(screen) }

    // MARK: Alerts

    /// Asks the server once. The request goes on when the user leaves the screen, because the server may
    /// have done it already. How it ended is on every screen of the alert, or in `alertResult` when there
    /// is none any more. Does nothing while an action on the same alert is on its way.
    public func changeAlert(_ id: String, title: String, _ action: AlertAction) {
        guard changingAlerts.insert(id).inserted else { return }
        for screen in alertScreens(id) { screen.result = nil }
        Task {
            let answer: Result<AlertChange, APIError>
            do throws(APIError) { answer = .success(try await source.alerts.change(id, action)) } catch {
                answer = .failure(error)
            }
            if case .success(let change) = answer {
                for screen in paths.values.joined() { screen.alertChanged(change.alert) }
            }
            let result = AlertResult(title: title, action: action, answer: answer)
            let shown = alertScreens(id)
            for screen in shown { screen.result = result }
            if shown.isEmpty { alertResult = result }
            changingAlerts.remove(id)
        }
    }

    public func dismissAlertResult() { alertResult = nil }

    private func alertScreens(_ id: String) -> [AlertScreen] {
        paths.values.joined().compactMap { screen in
            if case .alert(let alert) = screen, alert.id == id { alert } else { nil }
        }
    }
}

extension Screen {
    /// Puts a newer state of an alert in place of the older one. It stays in a list that it no longer belongs
    /// to until the next refresh.
    @MainActor fileprivate func alertChanged(_ alert: Alert) {
        switch self {
        case .list(let screen) where screen.list == .alerts:
            screen.rows.change { Alert($0).id == alert.id ? alert.merged(into: $0) : $0 }
        case .device(let screen): screen.changed(alert)
        case .alert(let screen): screen.changed(alert)
        default: break
        }
    }
}
