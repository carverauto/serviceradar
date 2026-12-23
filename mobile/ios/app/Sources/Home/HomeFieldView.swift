import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The first part of Home: the sentence, what it is about, and the answer to it.
struct HomeFieldView: View {
    let field: HomeField
    let board: StateBoard
    let place: Place
    let context: RowContext
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var height

    private var state: InstallationState { board.state }
    private var isOld: Bool { field.situation == .old }

    var body: some View {
        let outage = isOld ? nil : HomeOutage(state, now: context.now)
        StateField(ground) {
            Verdict(title, detail: detail, size: size).padding(.top, -4)
            if isOld, field.buttons.isEmpty { checking }
            // The answer stays on the first screen where there is little room.
            let isShort = textSize.isAccessibilitySize || height == .compact
            if isShort { buttons }
            if let outage { OutageView(outage: outage, now: context.now).padding(.top, 19) }
            if field.situation == .fault, outage == nil { alerts }
            if !isShort { buttons }
        }
    }

    private var ground: FieldState {
        switch field.situation {
        case .critical: .critical
        case .acknowledged: .criticalEdge
        case .fault: .warningEdge
        case .calm: .calm
        case .unknown: .unknown
        case .old: .old
        case .loading, .empty, .cameras: .plain
        }
    }

    private var size: Verdict.Size {
        switch field.situation {
        case .fault: .small
        case .old: .page
        case .critical, .acknowledged, .calm, .unknown, .loading, .empty, .cameras: .full
        }
    }

    private var title: String { field.situation == .cameras ? "Nothing to show here" : field.title ?? "" }

    private var detail: String {
        if field.situation == .cameras { return "Your role shows neither devices nor alerts." }
        // It is the title of the drawing below.
        return OldOutage.outage(of: field, state) == nil ? field.detail ?? "" : ""
    }

    private var checking: some View {
        ProgressView().padding(.horizontal, side).padding(.top, 12).accessibilityLabel("Loading")
    }

    // MARK: Warnings

    /// What is open when no device is offline.
    @ViewBuilder private var alerts: some View {
        let alerts = state.openAlerts(at: context.now).prefix(3)
        if !alerts.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(alerts.enumerated()), id: \.offset) { _, alert in
                    AlertLine(
                        alert: alert, detail: alert.stateText(me: state.access.email, context), context: context,
                        place: place)
                }
            }
            .padding(.top, Spacing.small)
        }
    }

    // MARK: Buttons

    @ViewBuilder private var buttons: some View {
        if !field.buttons.isEmpty {
            ButtonRow {
                ForEach(Array(field.buttons.enumerated()), id: \.offset) { index, button in
                    let isFirst = index == 0
                    Button {
                        press(button)
                    } label: {
                        if button == .tryAgain || button == .checkAgain {
                            Label(button.title, systemImage: "arrow.clockwise")
                        } else {
                            Text(button.title)
                        }
                    }
                    .buttonStyle(PillStyle(kind(button, isFirst), fills: isFirst, isBusy: isBusy(button)))
                    .disabled(isWaiting(button))
                }
            }
            .padding(.horizontal, side)
            .padding(.top, 18)
        }
    }

    private func kind(_ button: HomeButton, _ isFirst: Bool) -> PillStyle.Kind {
        switch button {
        case .tryAgain: .main
        case .checkAgain: .second
        default: isFirst ? .answer : .second
        }
    }

    private func isBusy(_ button: HomeButton) -> Bool {
        switch button {
        case .acknowledge(let alerts, _): alerts.contains { place.screens.changingAlerts.contains($0.id) }
        case .resolve(let alert): place.screens.changingAlerts.contains(alert.id)
        case .tryAgain, .checkAgain: board.isAsking
        case .open, .openDevice, .openAlerts: false
        }
    }

    /// The answer to several alerts can still be taken back, so there is nothing to press again.
    private func isWaiting(_ button: HomeButton) -> Bool {
        if case .acknowledge = button { place.screens.undo != nil } else { false }
    }

    private func press(_ button: HomeButton) {
        place.screens.press(button, in: place.tab)
        if button == .openAlerts { place.select(.alerts) }
    }
}
