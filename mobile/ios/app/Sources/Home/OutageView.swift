import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// What is offline, drawn as far as the server knows when it stopped.
struct OutageView: View {
    let outage: HomeOutage
    let now: Date
    /// The time of an old state.
    var end: Date?
    private var reading = Reading()
    @Environment(\.pageSide) private var side

    init(outage: HomeOutage, now: Date, end: Date? = nil) {
        self.outage = outage
        self.now = now
        self.end = end
    }

    private var formats: Formats { reading.formats }

    var body: some View {
        switch outage {
        case .devices(let lines):
            let groups = lines.map { FailedGroup(name: $0.name, steps: $0.steps) }
            if let order = FailureOrder(groups, now: now) { FailureOrderView(order, end: end, time: time) }
        case .sites(let lines):
            // The last line can stand for the sites that have no place in the drawing.
            let sites = lines.compactMap(site)
            let rest = lines.dropFirst(sites.count).first
            // Without all times and sizes there is no picture of the order.
            if sites.count + (rest == nil ? 0 : 1) == lines.count, sites.count > 1 {
                SiteOrderView(sites, now: now, end: end, time: time)
                if let rest {
                    Text("\(rest.name): \(formats.count(rest.count)) offline").font(TypeScale.detail.bold())
                        .padding(.horizontal, side).padding(.top, 10)
                }
            } else {
                CountBars(lines.map(count))
            }
        case .types(let lines): CountBars(lines.map(count))
        }
    }

    private func site(_ line: FailureLine) -> FailedSite? {
        guard let whole = line.whole, let at = line.steps.first?.at else { return nil }
        return FailedSite(name: line.name, devices: whole, offline: line.count, at: at)
    }

    private func count(_ line: FailureLine) -> CountBars.Item {
        CountBars.Item(name: line.name, count: line.count, text: formats.count(line.count))
    }

    private func time(_ at: Date) -> String { formats.point(at, now: now) }
}

/// What was offline when the server answered last.
struct OldOutage: View {
    let field: HomeField
    let state: InstallationState
    let context: RowContext

    /// Nil when the field is not about an old outage.
    static func outage(of field: HomeField, _ state: InstallationState) -> (HomeOutage, Date)? {
        guard field.situation == .old, !field.buttons.isEmpty, let at = state.home?.at,
            let outage = HomeOutage(state, now: at)
        else { return nil }
        return (outage, at)
    }

    var body: some View {
        if let (outage, at) = Self.outage(of: field, state) {
            SectionHeader((field.detail ?? "").trimmingCharacters(in: ["."]))
            OutageView(outage: outage, now: at, end: at)
        }
    }
}
