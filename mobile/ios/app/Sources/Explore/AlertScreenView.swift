import Accessibility
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

struct AlertScreenView: View {
    let screen: AlertScreen
    let place: Place
    private var reading = Reading()
    @Environment(\.scenePhase) private var scenePhase

    init(screen: AlertScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        // SwiftUI has an Alert too.
        let alert = screen.alert.value.map { ServiceRadarExplore.Alert($0) }
        let title = alert?.title ?? (screen.title.isEmpty ? "Alert" : screen.title)
        let result = screen.result?.message(installation: place.name, reading.context)
        content(alert, title: title, result: result)
            .whileVisible { await screen.keepFresh() }
            .onChange(of: result) {
                // Nothing else tells somebody who cannot see the screen. Nobody may hear it from a locked app,
                // which is in the background for its views.
                if scenePhase != .background, let result { AccessibilityNotification.Announcement(result).post() }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func content(
        _ alert: ServiceRadarExplore.Alert?, title: String, result: String?
    ) -> some View {
        if screen.alert.state == .failed(.notFound) {
            MessageView(symbol: "bell", title: title, message: APIError.notFound.message(for: place.name)) {}
        } else {
            let view = alert?.details(reading.context)
            List {
                Group {
                    Section {
                        PartRows(part: screen.alert, name: place.name) { _ in
                            if let view { RowItem(row: view.summary).accessibilityElement(children: .combine) }
                        }
                        if let result { Text(result).font(TypeScale.label) }
                        if let alert, place.access.canChangeAlerts {
                            AlertButtons(id: screen.id, alert: alert, screens: place.screens)
                        }
                    }
                    if let view {
                        Section { FieldRows(fields: view.fields) }
                        Section { RecordLinks(view: view, place: place) }
                    }
                }
                .listRowBackground(Palette.surface)
            }
            .screenBackground()
            .refreshable { await screen.alert.refresh() }
        }
    }
}

/// They wait for the answer to the last one.
private struct AlertButtons: View {
    let id: String
    let alert: ServiceRadarExplore.Alert
    let screens: Screens
    @State private var isResolving = false

    var body: some View {
        let isChanging = screens.changingAlerts.contains(id)
        FlowLayout(spacing: Spacing.small, lineSpacing: Spacing.small) {
            ForEach(alert.actions(now: Date()), id: \.self) { button($0) }
            if isChanging { ProgressView().accessibilityLabel("Loading") }
        }
        .buttonStyle(.bordered)
        .font(TypeScale.label)
        .disabled(isChanging)
        .alert("Resolve this alert?", isPresented: $isResolving) {
            Button("Resolve") { send(.resolve) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Pending notifications for it stop.")
        }
    }

    @ViewBuilder private func button(_ kind: AlertAction.Kind) -> some View {
        switch kind {
        case .acknowledge: Button(kind.label) { send(.acknowledge) }
        case .snooze:
            Menu(kind.label) {
                ForEach(SnoozeTime.allCases, id: \.self) { time in
                    Button(time.label) { send(.snooze(time)) }
                }
            }
            .menuStyle(.button)
        case .unsnooze: Button(kind.label) { send(.unsnooze) }
        case .resolve: Button(kind.label) { isResolving = true }
        }
    }

    private func send(_ action: AlertAction) { screens.changeAlert(id, title: alert.title, action) }
}
