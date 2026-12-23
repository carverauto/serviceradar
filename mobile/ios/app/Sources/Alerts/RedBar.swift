import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

extension View {
    /// The critical alert that nobody has, above the tab bar while Home and Alerts are not seen.
    func redBar(_ screens: Screens, on tab: AppTab) -> some View {
        modifier(RedBarAccessory(screens: screens, tab: tab))
    }

    /// What lies above the tab bar in one tab: Undo, and before iOS 26.1 the red bar.
    func stateStrips(_ screens: Screens, on tab: AppTab) -> some View {
        modifier(StateStrips(screens: screens, tab: tab))
    }
}

private struct RedBarAccessory: ViewModifier {
    let screens: Screens
    let tab: AppTab
    private var reading = Reading()

    init(screens: Screens, tab: AppTab) {
        self.screens = screens
        self.tab = tab
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            let bar = screens.barAlert(on: tab, reading.context)
            content.tabViewBottomAccessory(isEnabled: bar != nil) {
                if let bar { RedBar(bar: bar, screens: screens, tab: tab) }
            }
        } else {
            content
        }
    }
}

private struct StateStrips: ViewModifier {
    let screens: Screens
    let tab: AppTab
    @Environment(\.pageSide) private var side
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var reading = Reading()

    init(screens: Screens, tab: AppTab) {
        self.screens = screens
        self.tab = tab
    }

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if let undo = screens.undo {
                    UndoStrip(alerts: undo.alerts.count, seconds: undo.seconds) { screens.undoAcknowledge() }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if let bar = ownBar {
                    RedBar(bar: bar, screens: screens, tab: tab)
                }
            }
            .frame(maxWidth: 560)
            .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
            .padding(.horizontal, side)
            .padding(.bottom, screens.undo == nil && ownBar == nil ? 0 : 10)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: screens.undo == nil)
        }
    }

    /// Nil where the tab bar has it.
    private var ownBar: ServiceRadarExplore.AlertBand? {
        if #available(iOS 26.1, *) { nil } else { screens.barAlert(on: tab, reading.context) }
    }
}

extension Screens {
    /// Not while the user can still take back an acknowledgement, and not on the page of an alert, which has its own
    /// buttons.
    fileprivate func barAlert(on tab: AppTab, _ context: RowContext) -> ServiceRadarExplore.AlertBand? {
        if undo != nil { return nil }
        if case .alert? = path(of: tab).last { return nil }
        return redBar(on: tab, context)
    }
}

private struct RedBar: View {
    let bar: ServiceRadarExplore.AlertBand
    let screens: Screens
    let tab: AppTab

    var body: some View {
        if let link = AlertLink(bar.alert) {
            AlertBar(
                bar.alert.title, detail: bar.shortDetail, isBusy: screens.changingAlerts.contains(link.id),
                onOpen: { screens.openAlert(link.id, title: link.title, in: tab) },
                onAcknowledge: screens.access.canChangeAlerts ? { screens.acknowledge([link]) } : nil)
        }
    }
}
