import Foundation
import ServiceRadarCameras
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// Several acknowledgements that are not sent yet, because the server takes none back.
public struct AcknowledgeUndo: Equatable, Sendable {
    public let alerts: [AlertLink]
    public internal(set) var seconds = 5
}

/// Asked before an alert is resolved whose device is still offline, or may be.
public struct ResolveQuestion: Equatable, Sendable {
    public let alert: AlertLink
    public let title: String
    public let message: String
}

/// What the user does with alerts.
extension Screens {
    // MARK: Acknowledge

    /// Takes the alerts of Home, of the tab Alerts or of the red bar. Several wait some seconds for `undoAcknowledge`,
    /// and no others can be added to them.
    public func acknowledge(_ alerts: [AlertLink]) {
        guard alerts.count > 1 else {
            for alert in alerts { changeOne(alert, .acknowledge, isQuiet: true) }
            return
        }
        guard undo == nil else { return }
        undo = AcknowledgeUndo(alerts: alerts)
        undoTime = Task {
            while let seconds = undo?.seconds, seconds > 0 {
                do { try await source.time.sleep(.seconds(1)) } catch { return }
                undo?.seconds = seconds - 1
            }
            sendAcknowledgements()
        }
    }

    public func undoAcknowledge() {
        undo = nil
        undoTime?.cancel()
    }

    /// Does not wait any longer, for example because the user leaves the app.
    func sendAcknowledgements() {
        guard let alerts = undo?.alerts else { return }
        undoAcknowledge()
        let before = sending
        sending = Task {
            await before?.value
            var isAnyDone = false
            await LiveRequest.$isSet.withValue(true) {
                for alert in alerts where waits(alert) {
                    if await change(alert, .acknowledge, isQuiet: true)?.value == true { isAnyDone = true }
                }
            }
            if isAnyDone { acknowledged() }
        }
    }

    /// One of several may have been taken since the user pressed the button.
    private func waits(_ link: AlertLink) -> Bool {
        let known = board.state.open?.alerts.first { $0.id == link.id }
        return known.map { $0.waits(at: source.now()) } ?? true
    }

    private func acknowledged() {
        acknowledgements += 1
        // All that the app has are taken, but not all that there are.
        let state = board.state
        if state.open?.hasMoreCritical == true, state.unownedCritical(at: source.now()).isEmpty {
            Task { await board.refresh(.home) }
        }
    }

    // MARK: Resolve

    /// Resolves an alert, or asks first while its device is offline or not known.
    public func resolve(_ id: String, title: String) {
        if let question = question(about: AlertLink(id: id, title: title)) {
            self.question = question
        } else {
            changeAlert(id, title: title, .resolve)
        }
    }

    /// Nil when the device answers, or when the alert is about none.
    private func question(about link: AlertLink) -> ResolveQuestion? {
        let page = alertScreens(link.id).last
        let state = board.state
        let row = page?.alert.value.map(Alert.init) ?? state.open?.alerts.first { $0.id == link.id }
        guard let uid = row?.deviceUID else { return nil }
        guard let device = page?.facts?.device ?? state.alertDevices[uid] else {
            return ResolveQuestion(
                alert: link, title: "Resolve this alert?",
                message:
                    "The app does not know whether its device is online. Resolving closes the alert for everybody. "
                    + "It does not change the device.")
        }
        guard device.isOffline else { return nil }
        let offline = page?.facts?.site?.offline ?? state.home?.outage.bySite.first { $0.name == device.site }?.count
        let who =
            if let site = device.site, let offline, offline > 1 {
                "\(offline) devices at \(site) still do not answer."
            } else {
                "\(device.name) still does not answer."
            }
        return ResolveQuestion(
            alert: link, title: "Resolve while \(device.name) is offline?",
            message: "\(who) Resolving closes the alert for everybody. It does not change the devices.")
    }

    public func answerQuestion(resolve: Bool) {
        guard let alert = question?.alert else { return }
        question = nil
        if resolve { changeAlert(alert.id, title: alert.title, .resolve) }
    }

    // MARK: Changes

    /// Asks the server once. The request goes on when the user leaves the screen, because the server may
    /// have done it already. How it ended is on every screen of the alert, or in `alertResult` when there
    /// is none any more. Does nothing while an action on the same alert is on its way.
    public func changeAlert(_ id: String, title: String, _ action: AlertAction) {
        changeOne(AlertLink(id: id, title: title), action, isQuiet: false)
    }

    private func changeOne(_ alert: AlertLink, _ action: AlertAction, isQuiet: Bool) {
        guard let change = change(alert, action, isQuiet: isQuiet) else { return }
        Task { if await change.value, action == .acknowledge { acknowledged() } }
    }

    /// Returns whether the server did it. `isQuiet` when the user sees the result where they did it, so that only a
    /// failure needs words.
    private func change(_ alert: AlertLink, _ action: AlertAction, isQuiet: Bool) -> Task<Bool, Never>? {
        guard changingAlerts.insert(alert.id).inserted else { return nil }
        for screen in alertScreens(alert.id) { screen.result = nil }
        return Task { await finish(alert, action, isQuiet: isQuiet) }
    }

    private func finish(_ alert: AlertLink, _ action: AlertAction, isQuiet: Bool) async -> Bool {
        let id = alert.id
        let answer: Result<AlertChange, APIError>
        do throws(APIError) { answer = .success(try await source.alerts.change(id, action)) } catch {
            answer = .failure(error)
        }
        if case .success(let change) = answer {
            board.changed(change.alert)
            for screen in paths.values.joined() { screen.alertChanged(change.alert) }
        }
        let result = AlertResult(title: alert.title, action: action, answer: answer)
        let shown = alertScreens(id)
        for screen in shown { screen.result = result }
        // The first failure of several stays until the user has read it.
        if isQuiet ? !result.isDone && alertResult == nil : shown.isEmpty { alertResult = result }
        changingAlerts.remove(id)
        return result.isDone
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
        func update(_ rows: RowList) { rows.change { Alert($0).id == alert.id ? alert.merged(into: $0) : $0 } }
        switch self {
        case .list(let screen) where screen.list == .alerts: update(screen.rows)
        case .alerts(let screen): update(screen.resolved.rows)
        case .device(let screen): screen.changed(alert)
        case .alert(let screen): screen.changed(alert)
        default: break
        }
    }
}

// MARK: Buttons

extension Screens {
    /// Does what a button of the state field says.
    public func press(_ button: HomeButton, in tab: AppTab) {
        switch button {
        case .acknowledge(let alerts, _): acknowledge(alerts)
        case .open(let alert): openAlert(alert.id, title: alert.title, in: tab)
        case .openDevice(let id, let name): openDevice(id, title: name, in: tab)
        case .resolve(let alert): resolve(alert.id, title: alert.title)
        case .openAlerts: setPath([], of: .alerts)
        case .tryAgain, .checkAgain: Task { await board.refresh(.home) }
        }
    }

    /// The oldest critical alert that nobody has. Home and Alerts show it themselves.
    public func redBar(on tab: AppTab, _ context: RowContext) -> AlertBand? {
        if path(of: tab).isEmpty, tab == .home || tab == .alerts { return nil }
        return board.state.redBar(context)
    }
}
