import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore
import SwiftUI

/// Where a screen of devices, observability data or alerts is shown, and what it can open there.
@MainActor
struct Place {
    let tab: AppTab
    let screens: Screens
    let installation: Installation
    let openPage: (_ webPath: String) -> Void
    let openInstallations: () -> Void
    /// Goes to another tab.
    let select: (AppTab) -> Void
    /// It is the list of a tablet, which has what a row opens beside it.
    var isBesideDetail = false

    var access: ExploreAccess { screens.access }
    var name: String { installation.name }

    func hasPage(_ webPath: String) -> Bool { installation.address.pageURL(webPath) != nil }

    func open(_ row: ExploreRow, of list: ExploreList) { openFromList { screens.open(row, of: list, in: tab) } }
    func open(_ alert: AlertLink) { openFromList { screens.openAlert(alert.id, title: alert.title, in: tab) } }

    /// Beside a list, what `open` opens takes the place of what was there.
    func openFromList(_ open: () -> Void) {
        if isBesideDetail { screens.replacePath(of: tab, open) } else { open() }
    }
}

/// How times are written here, and how late it is.
struct Reading: DynamicProperty {
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale

    var formats: Formats { Formats(timeZone: timeZone, locale: locale) }
    var context: RowContext { RowContext(formats: formats, now: Date()) }

    /// "today", "yesterday" or "Fri, 19 Dec"
    func day(_ time: Date) -> String {
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        if calendar.isDateInToday(time) { return "today" }
        if calendar.isDateInYesterday(time) { return "yesterday" }
        let style = Date.FormatStyle(locale: locale, timeZone: timeZone)
        return time.formatted(style.weekday(.abbreviated).day().month(.abbreviated))
    }

    /// Recordings are looked at second by second, which the times of other screens leave out.
    func second(_ time: Date) -> String {
        formats.second(time, now: time)
    }
}

/// Runs something while the view is on the screen and the app is not in the background.
private struct WhileVisible: ViewModifier {
    let action: @MainActor () async -> Void
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.task(id: scenePhase == .background) {
            if scenePhase != .background { await action() }
        }
    }
}

extension View {
    func whileVisible(_ action: @escaping @MainActor () async -> Void) -> some View {
        modifier(WhileVisible(action: action))
    }
}
