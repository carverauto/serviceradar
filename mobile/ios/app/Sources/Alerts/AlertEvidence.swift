import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// What the server knows around an alert. A part without data has no place on the page.
struct AlertEvidence: View {
    let screen: AlertScreen
    let alert: ServiceRadarExplore.Alert
    let page: AlertPage
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side
    @Environment(\.timeZone) private var timeZone
    @State private var isShowingDetails = false

    private var formats: Formats { context.formats }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            drawings
            summary
            device
            others
            logs
            history
            details
        }
    }

    // MARK: What happened

    @ViewBuilder private var summary: some View {
        if let text = alert.summary {
            Text(text).font(TypeScale.body).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, side)
                .padding(.top, Spacing.medium)
        }
        if screen.facts == nil, screen.isLoadingFacts {
            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity).padding(.top, Spacing.large)
        }
        if let failure = screen.factsFailure {
            VStack(alignment: .leading, spacing: Spacing.small) {
                Problem(text: failure.message(for: place.name)) { Task { await screen.loadFacts(place.access) } }
            }
            .padding(.horizontal, side)
            .padding(.top, Spacing.medium)
        }
    }

    /// Nil while the time goes on.
    private var end: Date? { alert.status == .resolved ? screen.facts?.time.end : nil }

    @ViewBuilder private var drawings: some View {
        if let limit = page.limit {
            LimitChart(limit, end: end, isNow: page.isLimitNow, value: alert.metricText, time: time).padding(
                .top, Spacing.medium)
        }
        // Next to the measurement the others say little while the device answers.
        if let score = page.score, page.limit == nil || page.device?.isOffline == true {
            TimeScoreView(score, end: end, zone: timeZone, time: time).padding(.top, 14)
        }
    }

    // MARK: Around it

    @ViewBuilder private var device: some View {
        if let device = page.device {
            PageRowButton(
                symbol: "server.rack", isFault: device.isOffline, title: device.name, detail: device.detail(context)
            ) { place.screens.openDevice(device.uid, title: device.name, in: place.tab) }
            .padding(.top, Spacing.small)
        }
        if let text = page.site, let site = page.device?.site {
            PageRowButton(symbol: "building.2", isFault: true, title: text, detail: "") {
                place.screens.openList(.devices, text: PartQuery.offlineList(at: site), in: place.tab)
            }
        }
    }

    @ViewBuilder private var others: some View {
        if !page.others.isEmpty {
            SectionHeader("Other open alerts here")
            ForEach(Array(page.others.enumerated()), id: \.offset) { _, other in
                AlertLine(
                    alert: other, detail: other.stateText(me: place.screens.board.state.access.email, context),
                    context: context, place: place)
            }
        }
    }

    @ViewBuilder private var logs: some View {
        if !page.logs.isEmpty {
            SectionHeader("Logs at that time") {
                if let facts = screen.facts, !facts.uidsOfLogs.isEmpty {
                    Button("All lines") {
                        let query = PartQuery.logsList(ofAny: facts.uidsOfLogs, in: facts.time)
                        place.screens.openList(.logs, text: query, in: place.tab)
                    }
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                }
            }
            LogLines(lines: page.logs, context: context, place: place)
        }
    }

    @ViewBuilder private var history: some View {
        if !page.history.isEmpty {
            SectionHeader("History of this alert")
            EventList(
                page.history.map { step in
                    EventItem(
                        id: step.id, time: context.point(step.at), title: step.text, detail: "", mark: .action,
                        trouble: step.trouble)
                })
        }
    }

    // MARK: Everything else

    private var details: some View {
        DisclosureGroup("All details", isExpanded: $isShowingDetails) {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                FieldRows(fields: alert.details(context).fields)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
        }
        .font(TypeScale.heading)
        .tint(Palette.brand)
        .padding(.horizontal, side)
        .padding(.top, Spacing.aboveSection)
    }

    private func time(_ at: Date) -> String { formats.point(at, now: context.now) }
}

/// A row that opens another page, with its symbol.
struct PageRowButton: View {
    let symbol: String
    var isFault = false
    let title: String
    let detail: String
    /// One of several rows without a second line.
    var isLow = false
    let open: () -> Void
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                if !textSize.isAccessibilitySize {
                    Image(systemName: symbol).font(.system(size: 19)).frame(width: 26)
                        .foregroundStyle(isFault ? Status.critical.foreground : Palette.ink)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(TypeScale.heading)
                    if !detail.isEmpty { Text(detail).font(TypeScale.detail).foregroundStyle(Palette.muted) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward").foregroundStyle(Palette.muted).accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, isLow ? 6 : 10)
            .padding(.horizontal, side)
            .frame(minHeight: isLow ? 48 : 58)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Lines of a log. A tap opens one.
struct LogLines: View {
    let lines: [LogLine]
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(lines) { line in
                Button {
                    place.screens.openLog(line.row, in: place.tab)
                } label: {
                    LogLineView(line: line, context: context)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, side)
        .padding(.top, Spacing.xsmall)
    }
}

private struct LogLineView: View {
    let line: LogLine
    let context: RowContext

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { head }
                    VStack(alignment: .leading, spacing: 2) { head }
                }
                Text(line.text).font(TypeScale.detail).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.leading, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: Radius.bar).fill(color.bar).frame(width: 4).accessibilityHidden(true)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var head: some View {
        Text(context.formats.second(line.at, now: context.now)).font(TypeScale.caption.monospaced())
        if let word = line.word {
            Text(word).font(TypeScale.caption.weight(.semibold)).foregroundStyle(color.text)
        }
        if let source = line.source {
            Text(source).font(TypeScale.caption).foregroundStyle(Palette.muted).lineLimit(1).truncationMode(.middle)
        }
    }

    private var color: (bar: Color, text: Color) {
        switch line.level {
        case .error: (Status.critical.fill, Status.critical.foreground)
        case .warning: (Status.warning.fill, Status.warning.foreground)
        case .other: (Palette.outline, Palette.muted)
        }
    }
}
