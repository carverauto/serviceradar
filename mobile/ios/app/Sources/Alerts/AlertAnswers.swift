import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The bar below an alert: how the last answer ended, and what the user can do now.
struct AlertAnswers: View {
    let screen: AlertScreen
    let alert: ServiceRadarExplore.Alert
    /// How the last answer ended.
    let result: String?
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
            if Trial.on("oneButton") {
                Button("Acknowledge") { answer(.acknowledge) }.frame(maxWidth: .infinity, minHeight: 74)
            } else if canChange {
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
        .unless("noSheet") {
            $0.sheet(isPresented: $isSnoozing) {
                SnoozeSheet(name: screen.facts?.device?.name) { send(.snooze($0), as: .snooze) }.pageSides()
            }
        }
    }

    private var stage: AlertStage {
        if alert.isSnoozed(at: Date()) { return .snoozed }
        return alert.status == .acknowledged ? .acknowledged : .open
    }

    private var busy: AlertAnswer? {
        guard place.screens.changingAlerts.contains(screen.id) else { return nil }
        return sent ?? stage.answers.first
    }

    @ViewBuilder private var menu: some View {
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
            sent = answer
            place.screens.resolve(screen.id, title: alert.title)
        }
    }

    private func send(_ action: AlertAction, as answer: AlertAnswer) {
        sent = answer
        place.screens.changeAlert(screen.id, title: alert.title, action)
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
