import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The parts of the page of a device. A wide page has two columns.
struct DeviceParts: View {
    /// From here on two columns have room.
    private static let wide: CGFloat = 640

    let screen: DeviceScreen
    let page: DevicePage
    let context: RowContext
    let place: Place
    @State private var width: CGFloat = 0
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let text = page.site, let site = screen.site {
                PageRowButton(symbol: "building.2", isFault: true, title: text, detail: "") {
                    place.screens.openList(.devices, text: PartQuery.offlineList(at: site), in: place.tab)
                }
            }
            if width >= Self.wide, !textSize.isAccessibilitySize {
                TwoColumns {
                    ForEach(page.parts, id: \.self) { kind in
                        VStack(alignment: .leading, spacing: 0) { part(kind) }
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
                .padding(.horizontal, side - Spacing.medium)
                .environment(\.pageSide, Spacing.medium)
            } else {
                ForEach(page.parts, id: \.self) { part($0) }
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            width = $0
        }
    }

    @ViewBuilder private func part(_ kind: DevicePart) -> some View {
        switch kind {
        case .lastReply:
            PartSection("Last reply", page.lastReplies, place, retry: screen.retry) { replies in
                // With the largest text a sentence with the time stands in place of the drawing.
                SectionHeader(
                    textSize.isAccessibilitySize ? "Last reply" : page.lastReplyText(context) ?? "Last reply")
                RepliesChart(replies, end: endWord(replies), value: DeviceMeasure.reply.text, time: time)
            }
        case .availability:
            PartSection("Availability", page.uptime, place, retry: screen.retry) { uptime in
                UptimeSection(uptime: uptime, context: context)
            }
        case .logs:
            PartSection("Logs", page.logs, place, retry: screen.retry) { lines in logs(lines) }
        case .alerts:
            PartSection("Alerts", page.alerts, place, retry: screen.retry) { alerts in self.alerts(alerts) }
        case .ports:
            PartSection("Ports", page.ports, place, retry: screen.retry) { ports in
                PortsSection(ports: ports, note: page.portsNote, screen: screen, context: context, place: place)
            }
        case .measures: DeviceMeasures(screen: screen, page: page, context: context, place: place)
        case .busiest:
            if let ports = page.ports.value { BusiestPorts(ports: page.busiest(ports), screen: screen, place: place) }
        case .cameras:
            PartSection("Cameras", page.cameras, place, retry: screen.retry) { cameras in self.cameras(cameras) }
        case .related: related
        case .facts: FactsSection(fields: page.device.fields)
        }
    }

    private func time(_ at: Date) -> String { context.point(at) }

    /// Long after the failure the chart ends before now.
    private func endWord(_ replies: LastReplies) -> String {
        let end = replies.chart.window.now
        return context.now.timeIntervalSince(end) < 120 ? "now" : context.point(end)
    }

    // MARK: Small parts

    @ViewBuilder private func logs(_ lines: [LogLine]) -> some View {
        SectionHeader("Last log lines") {
            if let query = screen.logsOfOutage {
                Button("All lines") { place.screens.openList(.logs, text: query, in: place.tab) }
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            }
        }
        LogLines(lines: lines, context: context, place: place)
    }

    @ViewBuilder private func alerts(_ alerts: [ServiceRadarExplore.Alert]) -> some View {
        SectionHeader("Alerts")
        VStack(spacing: 0) {
            ForEach(Array(alerts.enumerated()), id: \.offset) { _, alert in
                AlertLine(
                    alert: alert, detail: alert.stateText(me: place.screens.board.state.access.email, context),
                    context: context, place: place)
            }
        }
        .padding(.top, -6)
    }

    @ViewBuilder private func cameras(_ cameras: [ExploreRow]) -> some View {
        SectionHeader("Cameras")
        ForEach(cameras) { row in
            let detail = [row.row.value, row.row.detail].compactMap(\.self).joined(separator: ", ")
            if place.access.cameras.canOpen {
                PageRowButton(
                    symbol: "video", isFault: row.row.status == .critical, title: row.row.title, detail: detail
                ) { place.screens.openCamera(row, in: place.tab) }
            } else {
                RowItem(row: row.row).accessibilityElement(children: .combine).pageSidePadding()
            }
        }
    }

    @ViewBuilder private var related: some View {
        SectionHeader("Related")
        ForEach(page.links, id: \.self) { list in
            PageRowButton(
                symbol: symbol(list), title: list == .alerts ? "All alerts" : list.title, detail: "", isLow: true
            ) { place.screens.openList(list, text: screen.query(for: list), in: place.tab) }
        }
    }

    private func symbol(_ list: ExploreList) -> String {
        switch list {
        case .logs: "text.alignleft"
        case .events: "list.bullet.rectangle"
        case .alerts: "bell"
        case .flows: "point.topleft.down.to.point.bottomright.curvepath"
        default: "magnifyingglass"
        }
    }
}

/// A part of the page of a device, or why it is not here.
struct PartSection<Value: Sendable, Content: View>: View {
    let title: String
    let section: DeviceSection<Value>
    let place: Place
    let retry: () -> Void
    let content: (Value) -> Content

    init(
        _ title: String, _ section: DeviceSection<Value>, _ place: Place, retry: @escaping () -> Void,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.title = title
        self.section = section
        self.place = place
        self.retry = retry
        self.content = content
    }

    var body: some View {
        switch section {
        case .none: EmptyView()
        case .shown(let value): content(value)
        case .failed(let error):
            SectionHeader(title)
            VStack(alignment: .leading, spacing: Spacing.small) {
                Problem(text: error.message(for: place.name), retry: retry)
            }
            .pageSidePadding()
        }
    }
}
