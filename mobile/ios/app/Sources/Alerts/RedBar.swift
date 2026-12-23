import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

extension View {
    /// The critical alert that nobody has, above the tab bar while Home and Alerts are not seen. `isBelowTabs` is false
    /// where a list beside a page has it.
    func redBar(_ screens: Screens, on tab: AppTab, isBelowTabs: Bool) -> some View {
        modifier(RedBarAccessory(screens: screens, tab: tab, isBelowTabs: isBelowTabs))
    }

    /// What lies above the tab bar in one tab: Undo, and before iOS 26.1 or below a list of a tablet the red bar.
    func stateStrips(_ screens: Screens, on tab: AppTab) -> some View {
        modifier(StateStrips(screens: screens, tab: tab))
    }
}

private struct RedBarAccessory: ViewModifier {
    let screens: Screens
    let tab: AppTab
    let isBelowTabs: Bool
    @Environment(\.verticalSizeClass) private var height
    private var reading = Reading()

    init(screens: Screens, tab: AppTab, isBelowTabs: Bool) {
        self.screens = screens
        self.tab = tab
        self.isBelowTabs = isBelowTabs
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            let bar = isBelowTabs && height != .compact ? screens.barAlert(on: tab, reading.context) : nil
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
    @Environment(\.isBesideDetail) private var isBesideDetail
    @Environment(\.verticalSizeClass) private var height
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
                } else if height != .compact, let bar = ownBar {
                    RedBar(bar: bar, screens: screens, tab: tab)
                }
            }
            .frame(maxWidth: 560)
            .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
            .padding(.horizontal, side)
            .padding(.bottom, screens.undo == nil && (ownBar == nil || height == .compact) ? 0 : 10)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: screens.undo == nil)
        }
        .overlay(alignment: .bottomTrailing) {
            // A bar would take the little height that there is. This stands beside the tabs.
            if height == .compact, let bar = screens.barAlert(on: tab, reading.context),
                let link = AlertLink(bar.alert)
            {
                Button {
                    screens.openAlert(link.id, title: link.title, in: tab)
                } label: {
                    SignMark(.critical, size: 24)
                        .frame(width: 50, height: 50)
                        .foregroundStyle(Tone.critical.ink)
                        .background(Palette.Field.critical, in: .circle)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .environment(\.tone, .critical)
                .accessibilityLabel("\(AlertSign.critical.word), \(link.title), \(bar.shortDetail)")
                .padding(.trailing, Spacing.small)
                .padding(.bottom, 14)
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
    }

    /// Nil where the tab bar has it.
    private var ownBar: ServiceRadarExplore.AlertBand? {
        if #available(iOS 26.1, *), !isBesideDetail { nil } else { screens.barAlert(on: tab, reading.context) }
    }
}

extension Screens {
    /// Not while the user can still take back an acknowledgement, and not on a page that has its own buttons for an
    /// alert.
    fileprivate func barAlert(on tab: AppTab, _ context: RowContext) -> ServiceRadarExplore.AlertBand? {
        if undo != nil { return nil }
        switch path(of: tab).last {
        case .alert: return nil
        case .device(let device) where device.page(context)?.answered != nil: return nil
        default: return redBar(on: tab, context)
        }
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
