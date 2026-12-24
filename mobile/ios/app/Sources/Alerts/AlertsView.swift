import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// Who has which open alert.
struct AlertsView: View {
    @Bindable var screen: AlertsScreen
    let place: Place
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: AlertsScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        ScrollView {
            // The ages count from now.
            TimelineView(.periodic(from: .now, by: 30)) { _ in content }
        }
        .background(Palette.canvas)
        .fullWidth()
        .refreshable { await refresh() }
        .notice(screen.board.state.failure?.message(for: place.name)) { Task { await refresh() } }
        .whileVisible { await screen.board.keepFresh(.alerts) }
        .firstPage("Alerts")
        .unless("noTop") {
            $0.toolbar {
                TopButton {
                    Button("Search", systemImage: "magnifyingglass") { place.screens.openList(.alerts, in: place.tab) }
                }
            }
        }
    }

    private func refresh() async {
        if screen.segment == .resolved { await screen.resolved.rows.refresh() }
        await screen.board.refresh(.alerts)
    }

    @ViewBuilder private var content: some View {
        let context = reading.context
        if let overview = screen.overview(context) {
            // The server may no longer say what is snoozed.
            let segment = overview.titles[screen.segment] == nil ? .open : screen.segment
            VStack(alignment: .leading, spacing: 0) {
                PageTitle("Alerts").padding(.horizontal, side)
                SegmentChoice(titles: overview.titles, chosen: $screen.segment)
                    .padding(.horizontal, side)
                    .padding(.vertical, Spacing.small)
                switch segment {
                case .open: open(overview, context)
                case .snoozed:
                    if overview.snoozed.isEmpty { empty("No snoozed alerts", nil) }
                    groups(overview.snoozed, context)
                case .resolved: ResolvedAlerts(screen: screen, place: place, limit: nil)
                }
            }
            .padding(.bottom, Spacing.large)
        } else if screen.board.state.failure == nil {
            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity).padding(.top, 120)
        }
    }

    // MARK: Open

    @ViewBuilder private func open(_ overview: AlertsOverview, _ context: RowContext) -> some View {
        if !overview.counts.isEmpty { counts(overview.counts) }
        if overview.band.count == 1 {
            RedBand(band: overview.band[0], context: context, place: place).padding(.top, Spacing.small)
        } else if !overview.band.isEmpty {
            RedBands(bands: overview.band, answer: overview.answer, place: place).padding(.top, Spacing.small)
        }
        if overview.band.isEmpty, overview.open.isEmpty {
            empty("No open alerts", overview.snoozed.isEmpty ? nil : "The snoozed ones are under Snoozed.")
            SectionHeader("Last resolved") {
                Button("All") { screen.segment = .resolved }.frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            }
            ResolvedAlerts(screen: screen, place: place, limit: 5)
        } else {
            groups(overview.open, context)
        }
        if overview.hasMore {
            Button("All open alerts") { place.screens.openList(.alerts, in: place.tab) }
                .font(TypeScale.label)
                .foregroundStyle(Palette.brand)
                .frame(minHeight: 48)
                .padding(.horizontal, side)
        }
    }

    private func groups(_ groups: [AlertsOverview.Group], _ context: RowContext) -> some View {
        ForEach(groups) { group in
            if screen.segment == .open { SectionHeader(group.title) }
            VStack(spacing: 0) {
                ForEach(Array(group.alerts.enumerated()), id: \.offset) { _, alert in
                    AlertLine(
                        alert: alert, detail: alert.lineText(me: screen.board.state.access.email, context),
                        context: context, place: place)
                }
            }
            .padding(.top, screen.segment == .open ? -6 : 0)
        }
    }

    private func empty(_ title: String, _ detail: String?) -> some View {
        Verdict(title, detail: detail ?? "", size: .page).padding(.top, Spacing.xlarge)
    }

    /// The numbers of the server, when there are more alerts than the app has.
    private func counts(_ counts: [AlertsOverview.Count]) -> some View {
        ButtonRow {
            ForEach(counts) { count in
                VStack(alignment: .leading, spacing: 2) {
                    Text(count.count).narrow(.figure)
                    HStack(spacing: 6) {
                        SignMark(count.level.sign, size: 15).accessibilityHidden(true)
                        Text(count.word).font(TypeScale.caption)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.selected, in: .rect(cornerRadius: Radius.control))
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, side)
        .padding(.vertical, Spacing.small)
    }
}

/// Open, snoozed or resolved. In the largest text sizes the choices stand below each other.
private struct SegmentChoice: View {
    let titles: [AlertSegment: String]
    @Binding var chosen: AlertSegment
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let segments = AlertSegment.allCases.filter { titles[$0] != nil }
        if textSize.isAccessibilitySize {
            VStack(spacing: 2) {
                ForEach(segments, id: \.self) { segment in
                    Button {
                        chosen = segment
                    } label: {
                        HStack {
                            Text(titles[segment] ?? "").font(TypeScale.button)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if segment == chosen { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                        .padding(12)
                        .background(segment == chosen ? Palette.segment : .clear, in: .rect(cornerRadius: 14))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(segment == chosen ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Palette.selected, in: .rect(cornerRadius: Radius.control))
        } else {
            Picker("Alerts", selection: $chosen) {
                ForEach(segments, id: \.self) { Text(titles[$0] ?? "").tag($0) }
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
        }
    }
}

/// Several critical alerts that nobody has, with one answer for all of them.
private struct RedBands: View {
    let bands: [ServiceRadarExplore.AlertBand]
    let answer: HomeButton
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        ServiceRadarUI.AlertBand(title, detail: "Not acknowledged") {
            VStack(spacing: 0) {
                ForEach(bands) { row($0) }
            }
            .padding(.horizontal, side)
        } actions: {
            if place.access.canChangeAlerts, case .acknowledge(let alerts, _) = answer {
                Button(answer.title) { place.screens.acknowledge(alerts) }
                    .buttonStyle(
                        PillStyle(
                            .answer, fills: true,
                            isBusy: alerts.contains { place.screens.changingAlerts.contains($0.id) })
                    )
                    // It can still be taken back.
                    .disabled(place.screens.undo != nil)
            }
        }
    }

    private var title: String {
        guard case .acknowledge(let alerts, let isAll) = answer else { return "" }
        return isAll ? "\(alerts.count) critical alerts" : "More than \(alerts.count) critical alerts"
    }

    private func row(_ band: ServiceRadarExplore.AlertBand) -> some View {
        Button {
            if let link = AlertLink(band.alert) { place.open(link) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(band.alert.title).font(TypeScale.heading)
                    Text(band.detail).font(TypeScale.detail).foregroundStyle(Tone.critical.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward").foregroundStyle(Tone.critical.muted).accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 9)
            .overlay(alignment: .top) { Tone.critical.line.frame(height: 0.5) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A critical alert that nobody has.
private struct RedBand: View {
    let band: ServiceRadarExplore.AlertBand
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        ServiceRadarUI.AlertBand(band.alert.title, detail: band.detail) {
            if let since = band.offlineSince { strip(since) }
        } actions: {
            if let link = AlertLink(band.alert) {
                if place.access.canChangeAlerts {
                    Button("Acknowledge") { place.screens.acknowledge([link]) }
                        .buttonStyle(
                            PillStyle(.answer, fills: true, isBusy: place.screens.changingAlerts.contains(link.id)))
                }
                Button("Open") { place.open(link) }
                    .buttonStyle(PillStyle(.second, fills: !place.access.canChangeAlerts))
            }
        }
    }

    /// Its device answered until then. The strip runs off the screen, because it still does not answer.
    private func strip(_ since: Date) -> some View {
        // The time before it takes about a third.
        let length = max(3600, 1.5 * context.now.timeIntervalSince(since))
        let window = TimeWindow(start: context.now - length, now: context.now)
        return VStack(alignment: .leading, spacing: 6) {
            AnswerStrip([.init(from: since, to: nil)], in: window)
            HStack {
                Text(context.point(window.start))
                Spacer()
                Text("now").padding(.trailing, side)
            }
            .font(TypeScale.caption)
            .foregroundStyle(Tone.critical.muted)
        }
        .padding(.leading, side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Offline since \(context.point(since))")
    }
}

/// What was resolved in the last seven days, the newest first.
private struct ResolvedAlerts: View {
    let screen: AlertsScreen
    let place: Place
    /// Nil for all of them.
    let limit: Int?
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: AlertsScreen, place: Place, limit: Int?) {
        self.screen = screen
        self.place = place
        self.limit = limit
    }

    var body: some View {
        let context = reading.context
        let contents = screen.resolved.contents(installation: place.name, context)
        LazyVStack(alignment: .leading, spacing: 0) {
            if contents.isLoading {
                ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity).padding(Spacing.large)
            }
            if let message = contents.message ?? contents.failure {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    Problem(
                        text: message, retry: contents.canRetry ? { Task { await screen.resolved.rows.retry() } } : nil)
                }
                .padding(.horizontal, side)
                .padding(.vertical, Spacing.medium)
            }
            ForEach(contents.rows.prefix(limit ?? .max)) { row in
                line(ServiceRadarExplore.Alert(row.source), context)
            }
            if limit == nil, contents.hasMore { NextPage(list: screen.resolved.rows.results) }
        }
        .whileVisible { await screen.resolved.keepFresh() }
    }

    private func line(_ alert: ServiceRadarExplore.Alert, _ context: RowContext) -> some View {
        AlertLine(
            alert: alert, detail: alert.endText, context: context, place: place,
            age: alert.resolvedAt.map(context.point))
    }
}

extension ServiceRadarExplore.Alert.Level {
    fileprivate var sign: AlertSign {
        switch self {
        case .critical: .critical
        case .warning: .warning
        case .info: .info
        }
    }
}
