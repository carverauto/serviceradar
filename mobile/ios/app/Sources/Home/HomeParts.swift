import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// An alert in a list. A tap opens it.
struct AlertLine: View {
    let alert: ServiceRadarExplore.Alert
    let detail: String
    let context: RowContext
    let place: Place
    /// In place of how long it is there.
    var age: String?

    var body: some View {
        Button {
            if let link = AlertLink(alert) { place.open(link) }
        } label: {
            AlertRow(
                alert.sign(at: context.now), title: alert.title, detail: detail,
                age: age ?? alert.age(at: context.now) ?? ""
            )
            .background(isChosen ? Palette.selected : .clear)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    /// It stands beside the list.
    private var isChosen: Bool {
        guard place.isBesideDetail, case .alert(let page)? = place.screens.path(of: place.tab).first else {
            return false
        }
        return page.id == alert.id
    }
}

extension ServiceRadarExplore.Alert {
    func sign(at now: Date) -> AlertSign {
        if status == .resolved { return .resolved }
        if isSnoozed(at: now) { return .snoozed }
        return switch level {
        case .critical: .critical
        case .warning: .warning
        case .info: .info
        }
    }
}

/// What is offline besides the sentence.
struct OtherOutages: View {
    let state: InstallationState
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        let others = HomeOutage.others(state, context)
        if !others.isEmpty {
            SectionHeader("Also offline")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(others) { other in
                    if let site = other.site {
                        Button {
                            place.screens.openList(.devices, text: PartQuery.offlineList(at: site), in: place.tab)
                        } label: {
                            row(other.text, isLink: true)
                        }
                        .buttonStyle(.plain)
                    } else {
                        row(other.text, isLink: false)
                    }
                }
            }
            .padding(.horizontal, side)
        }
    }

    private func row(_ text: String, isLink: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "xmark.circle.fill").foregroundStyle(Status.critical.foreground)
                .accessibilityHidden(true)
            Text(text).font(TypeScale.body).multilineTextAlignment(.leading)
            Spacer(minLength: Spacing.small)
            if isLink {
                Image(systemName: "chevron.forward").foregroundStyle(Palette.muted).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 52)
        .overlay(alignment: .bottom) { Palette.line.frame(height: 0.5) }
        .contentShape(.rect)
    }
}

/// The alerts of the last 12 hours, with how long each of them lasted.
struct LastHoursView: View {
    let state: InstallationState
    let context: RowContext
    let isOld: Bool
    let place: Place
    @Environment(\.pageSide) private var side

    private static let none = "No alert was raised in the last 12 hours."
    private static let failed = "The last hours could not be loaded."

    var body: some View {
        // An old state ends at its own time.
        let at = isOld ? state.home?.at ?? context.now : context.now
        let lines = HourLine.last(state, RowContext(formats: context.formats, now: at))
        if state.access.hasAlerts, state.home != nil {
            SectionHeader("Last 12 hours") {
                if isOld {
                    Text("until \(context.point(at))").font(TypeScale.detail).foregroundStyle(Palette.muted)
                }
            }
            if let note = lines == nil ? Self.failed : lines?.isEmpty == true ? Self.none : nil {
                Text(note).font(TypeScale.body).foregroundStyle(Palette.muted).padding(.horizontal, side)
            }
            if let lines, !lines.isEmpty {
                EventList(lines.map(item)) { id in
                    if let line = lines.first(where: { $0.id == id }), let link = AlertLink(line.alert) {
                        place.open(link)
                    }
                }
            }
            Button("All alerts") {
                place.screens.setPath([], of: .alerts)
                place.select(.alerts)
            }
            .font(TypeScale.label)
            .foregroundStyle(Palette.brand)
            .frame(minHeight: 44)
            .padding(.horizontal, side)
        }
    }

    private func item(_ line: HourLine) -> EventItem {
        let sign: AlertSign? =
            if case .open = line.mark { line.alert.sign(at: context.now) } else { nil }
        return EventItem(
            id: line.id, time: context.point(line.at), title: line.title, detail: line.detail, mark: line.mark,
            sign: sign)
    }
}

/// What there is, when nothing stands out.
struct DeviceTypesView: View {
    let state: InstallationState
    let context: RowContext

    var body: some View {
        if let types = DeviceTypes(state) {
            SectionHeader("Devices by type")
            CountBars(
                types.lines.map {
                    CountBars.Item(name: $0.name, count: $0.count, text: context.formats.count($0.count))
                }, isFault: false)
        }
    }
}

/// The first steps with a new installation. The user takes them in the browser.
struct WaysToAddDevices: View {
    @Environment(\.pageSide) private var side

    var body: some View {
        SectionHeader("Ways to add devices")
        VStack(alignment: .leading, spacing: 0) {
            way(
                "desktopcomputer", "Install an agent",
                "On a server or a small computer. It scans the networks you choose and finds switches, servers and "
                    + "printers.")
            way("wifi", "Connect a controller", "Reads access points and firewalls from the system that runs them.")
            way("video", "Add cameras", "Directly, or from the recorder that has them.")
        }
        .padding(.horizontal, side)
    }

    private func way(_ symbol: String, _ title: String, _ detail: String) -> some View {
        RowLabel(symbol: symbol, title: title, detail: detail)
            .padding(.vertical, 10)
            .accessibilityElement(children: .combine)
    }
}

/// The place of Home until the first answer.
struct HomeSkeleton: View {
    @Environment(\.pageSide) private var side

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            block(300, 34)
            block(226, 34).padding(.top, 10)
            block(270, 16).padding(.top, 12)
            VStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { _ in
                    HStack(spacing: 20) {
                        block(102, 14)
                        Rectangle().fill(Palette.selected).frame(height: 8)
                    }
                }
            }
            .padding(.top, 34)
            .padding(.trailing, -side)
            HStack(spacing: Spacing.betweenButtons) {
                Capsule().fill(Palette.selected).frame(height: 54)
                Capsule().fill(Palette.selected).frame(width: 87, height: 54)
            }
            .padding(.top, 28)
            block(130, 20).padding(.top, 44)
            ForEach(0..<4, id: \.self) { _ in
                HStack(alignment: .top, spacing: 40) {
                    block(40, 14)
                    VStack(alignment: .leading, spacing: 8) {
                        block(210, 15)
                        block(150, 12)
                    }
                }
                .padding(.top, 24)
            }
        }
        .padding(.horizontal, side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }

    private func block(_ width: CGFloat, _ height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 6).fill(Palette.selected).frame(width: width, height: height)
    }
}
