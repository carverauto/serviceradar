import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The ways to devices, observability data, alerts and cameras. A second open of what is already on top does nothing.
extension Screens {
    /// Opens the dashboard that the user chose as home on the server.
    public func openHomeDashboard(in tab: AppTab) {
        if let home = homeDashboard { openDashboard(home.type, id: home.id, title: home.title, in: tab) }
    }

    /// `title` is what to show until the device is here.
    public func openDevice(_ uid: String, title: String, in tab: AppTab) {
        if case .device(let shown)? = paths[tab]?.last, shown.uid == uid { return }
        push(.device(DeviceScreen(uid, title: title, source: source)), tab)
    }

    /// Opens a row of the tab Devices.
    public func openDevice(_ row: DeviceRow, in tab: AppTab) {
        if let uid = row.source.key { openDevice(uid, title: row.source.row.title, in: tab) }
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

    public func openLog(_ row: SRQLRow, in tab: AppTab) {
        if case .record(let shown)? = paths[tab]?.last, shown.list == .logs, shown.row == row { return }
        push(.record(RecordScreen(.logs, row: row)), tab)
    }

    public func openTrace(_ id: String, summary: SRQLRow? = nil, in tab: AppTab) {
        if case .trace(let shown)? = paths[tab]?.last, shown.id == id { return }
        push(.trace(TraceScreen(id, summary: summary, source: source)), tab)
    }

    /// All ports of the device. The page opens on the choice.
    public func openPorts(of device: DeviceScreen, on choice: PortChoice, in tab: AppTab) {
        if case .ports? = paths[tab]?.last { return }
        push(.ports(PortsScreen(device, choice)), tab)
    }

    /// A port, as its row in the list of the device says.
    public func openInterface(_ row: SRQLRow, of device: DeviceScreen, in tab: AppTab) {
        if case .interface? = paths[tab]?.last { return }
        push(.interface(InterfaceScreen(device.uid, row: row, isOffline: device.isOffline, source: source)), tab)
    }

    /// Opens a row of a list of cameras, or of the cameras of a device.
    public func openCamera(_ row: ExploreRow, in tab: AppTab) {
        guard access.cameras.canOpen, let id = row.key else { return }
        if case .camera(let shown)? = paths[tab]?.last, shown.id == id { return }
        push(.camera(CameraScreen(id, row: row, access: access.cameras, source: cameras)), tab)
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
        let shown: ListScreen? =
            switch before {
            case .list(let shown)?: shown
            case .devices(let screen)?: screen.list
            default: nil
            }
        if let shown, shown.list == list {
            paths[tab]?.removeLast()
            return shown.show(editor.text)
        }
        // The first screen of a tab stays.
        if case .list? = before, path(of: tab).count > 1 { paths[tab]?.removeLast(2) }
        push(.list(ListScreen(list, text: editor.text, source: source)), tab)
    }

    private func push(_ screen: Screen, _ tab: AppTab) { paths[tab]?.append(screen) }
}
