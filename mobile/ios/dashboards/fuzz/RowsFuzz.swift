import Foundation
import ServiceRadarDashboards
import ServiceRadarExplore

private let context = RowContext(
    formats: Formats(timeZone: .gmt, locale: Locale(identifier: "en_US")),
    now: Date(timeIntervalSince1970: 1_781_265_600))

/// Every screen can show every row. Each row has its own ID, which the lists rely on.
func checkRows(of result: SRQLResult) {
    let lists = ExploreList.allCases.map(\.pages) + [.interfaces, .cameras]
    // The same page twice is what a list gets when many new rows arrive.
    for list in lists { checkIDs(list.rows([result, result], context)) }
    for text in ["in:devices", "in:timeseries_metrics bucket:5m"] {
        let view = ResultView([result], text: text, context)
        precondition(view.rows.count == result.rows.count)
        checkIDs(view.rows)
        check(view.chart)
    }
    for row in result.rows {
        for list in ExploreList.allCases { _ = list.record(row, context) }
        _ = Alert(row).details(context)
        _ = Alert(row).actions(now: context.now)
        _ = DeviceView(row, uid: "device", context)
        _ = InterfaceView(row, isOffline: true, context)
    }
    let trace = TraceView(summary: result.rows.first, spans: result.rows, hasMore: result.next != nil, context)
    precondition(trace.spans.count == result.rows.count)
    for bar in trace.spans.compactMap(\.bar) { precondition(bar.start >= 0 && bar.start <= bar.end && bar.end <= 1) }
    for chart in UsageChart.allCases { check(chart.chart(result.rows, context.formats)) }
    checkDevices(result.rows)
}

/// What the tabs Devices and Cameras and the page of a device make of rows.
private func checkDevices(_ rows: [SRQLRow]) {
    if let tally = DeviceTally(rows) {
        for site in tally.sites { _ = site.text(context.formats) }
        _ = DeviceSegment.allCases.map { $0.title(tally.count($0, at: nil), context.formats) }
    }
    _ = CameraTally(rows)?.sentence(context.formats)
    for row in rows.prefix(1) {
        guard let uptime = DeviceUptime(row, changes: rows, now: context.now) else { continue }
        for (before, after) in zip(uptime.spans, uptime.spans.dropFirst()) { precondition(before.to == after.from) }
    }
    if let ports = DevicePorts(rows, received: rows, sent: rows, errors: rows, isOffline: false, context) {
        _ = (ports.title, ports.faults, ports.onPage)
        precondition(ports.groups(.all).flatMap(\.ports).count == ports.ports.count)
        for load in ports.ports.compactMap(\.load) { precondition((0...1).contains(load)) }
    }
    for measure in DeviceMeasure.all {
        for value in measure.samples(rows).compactMap(\.value) { _ = measure.text(value) }
    }
    for direction in Traffic.allCases {
        for value in direction.samples(rows).compactMap(\.value) { _ = Traffic.text(value) }
    }
}

func checkAnswers(_ input: Data) {
    if let change = try? AlertChange(document: input) { _ = change.message(for: .snooze(.hour), context) }
    if let catalog = try? SRQLCatalog(document: input) {
        let text = "in:devices s"
        let completion = Completion(catalog, text, at: text.endIndex)
        for word in completion.words { precondition(completion.applying(word, to: text).text.hasPrefix("in:devices ")) }
    }
    _ = try? SavedQueries(user: "user", document: input)
}

private func checkIDs(_ rows: [ExploreRow]) {
    precondition(Set(rows.map(\.id)).count == rows.count)
    // Written only when they are read.
    for row in rows { _ = row.row }
}

private func check(_ chart: LineChart?) {
    for spot in (chart?.lines ?? []).flatMap(\.parts).joined() {
        precondition((0...1).contains(spot.x) && (0...1).contains(spot.y))
    }
}
