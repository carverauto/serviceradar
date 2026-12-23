import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The bar below an alert, or below its device: how the last answer ended, and what the user can do now.
struct AlertAnswers: View {
    let alert: ServiceRadarExplore.Alert
    /// The name of its device.
    let device: String?
    /// How the last answer ended.
    let result: String?
    var isOnItsPage = true
    let place: Place
    @State private var isSnoozing = false
    @State private var sent: AlertAnswer?
    @Environment(\.pageSide) private var side

    private var canChange: Bool { place.access.canChangeAlerts && alert.isUnresolved }
    private var webPath: String? { alert.id.flatMap { webPagePath("/alerts", $0) } }

    var body: some View {
        VStack(spacing: 0) {
            if let result {
                Text(result).font(TypeScale.label)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, side)
                    .padding(.vertical, 12)
                    .background(Palette.raised)
                    .overlay(alignment: .top) { Palette.line.frame(height: 0.5) }
            }
            if canChange {
                AnswerBar(stage, busy: busy, onAnswer: answer) { menu }
            } else if let webPath, place.hasPage(webPath) {
                Button("Open in browser") { place.openPage(webPath) }
                    .buttonStyle(PillStyle(.second, fills: true))
                    .padding(.horizontal, side)
                    .padding(.vertical, 10)
                    .background(Palette.surface)
                    .overlay(alignment: .top) { Palette.line.frame(height: 0.5) }
            }
        }
        .sheet(isPresented: $isSnoozing) {
            SnoozeSheet(name: device) { send(.snooze($0), as: .snooze) }.pageSides()
        }
    }

    private var stage: AlertStage {
        if alert.isSnoozed(at: Date()) { return .snoozed }
        return alert.status == .acknowledged ? .acknowledged : .open
    }

    private var busy: AlertAnswer? {
        guard let id = alert.id, place.screens.changingAlerts.contains(id) else { return nil }
        return sent ?? stage.answers.first
    }

    @ViewBuilder private var menu: some View {
        if !isOnItsPage, let link = AlertLink(alert) {
            Button("Open alert", systemImage: "bell") { place.open(link) }
        }
        ForEach(others, id: \.self) { kind in
            Button(kind.label, systemImage: symbol(kind)) { answer(AlertAnswer(kind)) }
        }
        if let webPath, place.hasPage(webPath) {
            Button("Open in browser", systemImage: "safari") { place.openPage(webPath) }
        }
    }

    /// What the server takes now and no button has.
    private var others: [AlertAction.Kind] {
        alert.actions(now: Date()).filter { !stage.answers.contains(AlertAnswer($0)) }
    }

    private func symbol(_ kind: AlertAction.Kind) -> String {
        switch kind {
        case .acknowledge: "checkmark.circle"
        case .snooze: "bell.slash"
        case .unsnooze: "bell"
        case .resolve: "checkmark"
        }
    }

    private func answer(_ answer: AlertAnswer) {
        switch answer {
        case .acknowledge: send(.acknowledge, as: answer)
        case .snooze: isSnoozing = true
        case .endSnooze: send(.unsnooze, as: answer)
        case .resolve:
            guard let id = alert.id else { return }
            sent = answer
            place.screens.resolve(id, title: alert.title)
        }
    }

    private func send(_ action: AlertAction, as answer: AlertAnswer) {
        guard let id = alert.id else { return }
        sent = answer
        place.screens.changeAlert(id, title: alert.title, action)
    }
}

extension AlertAnswer {
    fileprivate init(_ kind: AlertAction.Kind) {
        self =
            switch kind {
            case .acknowledge: .acknowledge
            case .snooze: .snooze
            case .unsnooze: .endSnooze
            case .resolve: .resolve
            }
    }
}
