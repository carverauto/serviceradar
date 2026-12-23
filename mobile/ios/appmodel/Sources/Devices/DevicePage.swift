import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing
import ServiceRadarExplore

/// A part of the page of a device.
public enum DeviceSection<Value: Sendable>: Sendable {
    /// Without data, not here yet, or not for this user. It has no place on the page.
    case none
    case shown(Value)
    case failed(APIError)

    public var value: Value? { if case .shown(let value) = self { value } else { nil } }

    @MainActor init(_ part: Part<[SRQLRow]>?, _ make: ([SRQLRow]) -> Value?) {
        switch part?.state {
        // To load what the server refuses again would not help.
        case nil, .loading, .failed(.forbidden), .failed(.rejected): self = .none
        case .shown(let rows, _): self = make(rows).map(Self.shown) ?? .none
        case .empty: self = make([]).map(Self.shown) ?? .none
        case .failed(let error): self = .failed(error)
        }
    }

    /// "shown" or "failed", or nil without a place on the page.
    public var word: String? {
        switch self {
        case .none: nil
        case .shown: "shown"
        case .failed: "failed"
        }
    }
}

/// What can have a place on the page of a device, by its name in the scenarios.
public enum DevicePart: String, Sendable {
    case lastReply = "Last reply"
    case availability = "Availability"
    case logs = "Logs"
    case alerts = "Alerts"
    case ports = "Ports"
    case measures = "Measures"
    case busiest = "Busiest ports"
    case cameras = "Cameras"
    /// The links to the lists.
    case related = "Related"
    case facts = "Facts"

    fileprivate static let online: [Self] = [
        .alerts, .availability, .ports, .measures, .busiest, .cameras, .related, .facts,
    ]
    fileprivate static let offline: [Self] = [
        .lastReply, .availability, .logs, .alerts, .measures, .ports, .cameras, .related, .facts,
    ]
}

/// What the page of a device says.
public struct DevicePage: Sendable {
    /// So few ports need no drawing.
    public static let fewPorts = 3
    static let nothingMeasured = "No measurements in the last 24 hours."

    public let device: DeviceView
    /// "This device was deleted."
    public let note: String?
    /// "12 of 31 devices are offline at Porto", for a device that is offline.
    public let site: String?
    public let lastReplies: DeviceSection<LastReplies>
    /// The last ones before and after it stopped, the newest first.
    public let logs: DeviceSection<[LogLine]>
    public let alerts: DeviceSection<[Alert]>
    /// The one that the answer bar is about.
    public let answered: Alert?
    public let uptime: DeviceSection<DeviceUptime>
    public let ports: DeviceSection<DevicePorts>
    /// "The errors of the ports could not be loaded."
    public let portsNote: String?
    /// The names of what can be drawn.
    public let measures: DeviceSection<[DeviceMeasure]>
    public let cameras: DeviceSection<[ExploreRow]>
    /// The lists that have more about the device.
    public let links: [ExploreList]

    /// "Last reply at 11:42"
    public func lastReplyText(_ context: RowContext) -> String? {
        lastReplies.value.map { "Last reply at \(context.point($0.last.at))" }
    }
}

extension DeviceScreen {
    /// Whether the page has answers to an alert at its end.
    public var hasAnswers: Bool { identity.value != nil && answeredAlert != nil }

    /// Nil before the device is here.
    public func page(_ context: RowContext) -> DevicePage? {
        guard let row = identity.value else { return nil }
        let device = DeviceView(row, uid: uid, context)
        let isOffline = device.standing == .offline
        let alerts = DeviceSection(alerts) { rows in
            let alerts = rows.map(Alert.init).filter(\.isUnresolved)
            return alerts.isEmpty ? nil : alerts
        }
        let page = DevicePage(
            device: device, note: device.note, site: isOffline ? siteText(context) : nil,
            lastReplies: DeviceSection(isOffline ? outage?.replies : nil) { rows in
                outage.flatMap { outage in
                    let time = AlertTime(stopped: outage.start, now: context.now)
                    return LastReplies(AlertFacts.replies(rows), in: TimeWindow(start: time.start, now: time.end))
                }
            },
            logs: DeviceSection(isOffline ? outage?.logs : nil) { rows in
                let lines = rows.compactMap(LogLine.init)
                return lines.isEmpty ? nil : lines
            },
            alerts: alerts, answered: answeredAlert,
            uptime: DeviceSection(changes) { DeviceUptime(row, changes: $0, now: context.now) },
            ports: ports(context), portsNote: portsNote,
            measures: measureNames,
            cameras: DeviceSection(cameras) { rows in
                rows.isEmpty ? nil : RowPages.cameras.rows(rows, context)
            }, links: links)
        let isNothingKnown = device.standing == .unknown && device.length == nil && page.sections.isEmpty
        return page.note == nil && isNothingKnown && isNothingMeasured ? page.with(DevicePage.nothingMeasured) : page
    }

    /// The server has answered both questions about the measurements, and has none.
    private var isNothingMeasured: Bool {
        !isLoading && measures.isEmpty
            && MeasureSource.allCases.allSatisfy { source in
                measured[MeasureKey(source: source, range: .last24Hours)]?.answer != nil
            }
    }

    private var portsNote: String? {
        guard ports.value != nil, case .failed? = load?.errors.state else { return nil }
        return "The errors of the ports could not be loaded."
    }

    public func ports(_ context: RowContext) -> DeviceSection<DevicePorts> {
        // Before the errors are known it would say that all is well.
        guard let state, state.isOffline || !isLoadingLoad else { return .none }
        return DeviceSection(ports) { rows in
            DevicePorts(
                rows, received: load?.received.answer, sent: load?.sent.answer, errors: load?.errors.answer ?? [],
                isOffline: state.isOffline, context)
        }
    }

    /// Fails when nothing is known and one of the answers is missing.
    private var measureNames: DeviceSection<[DeviceMeasure]> {
        let names = measures
        if !names.isEmpty { return .shown(names) }
        let failures = MeasureSource.allCases.compactMap { source -> APIError? in
            guard case .failed(let error)? = measured[MeasureKey(source: source, range: .last24Hours)]?.state,
                error != .forbidden, !error.isRefusal
            else { return nil }
            return error
        }
        return failures.first.map(DeviceSection.failed) ?? .none
    }

    private func siteText(_ context: RowContext) -> String? {
        guard let name = site, let rows = siteCounts?.value else { return nil }
        return DeviceCounts(rows).offlineText(at: name, context.formats)
    }

    /// The most severe one that nobody acknowledged, else the most severe one, and the oldest of several.
    static func answered(_ alerts: [Alert]) -> Alert? {
        func isFirst(_ left: Alert, _ right: Alert) -> Bool {
            let (first, second) = (left.raisedAt ?? .distantFuture, right.raisedAt ?? .distantFuture)
            return left.level == right.level ? first < second : left.level > right.level
        }
        return alerts.filter { $0.status != .acknowledged }.min(by: isFirst) ?? alerts.min(by: isFirst)
    }

    /// Loads the parts again that failed.
    public func retry() {
        if case .failed = identity.state { identity.retry() }
        for part in [changes, alerts, ports, cameras, outage?.replies, outage?.logs].compactMap(\.self)
            + Array(measured.values) + (load?.all ?? [])
        {
            if case .failed = part.state { part.retry() }
        }
    }
}

extension DevicePage {
    /// The parts that have a place on the page.
    public var sections: [(title: String, word: String)] {
        parts.compactMap { part in word(of: part).map { (part.rawValue, $0) } }
    }

    /// All that stands on the page, from top to bottom.
    public var parts: [DevicePart] {
        (device.standing == .offline ? DevicePart.offline : DevicePart.online).filter { part in
            switch part {
            case .busiest: ports.value.map { $0.ports.count > Self.fewPorts && !busiest($0).isEmpty } == true
            case .related: !links.isEmpty
            case .facts: !device.fields.isEmpty
            default: word(of: part) != nil
            }
        }
    }

    public func busiest(_ ports: DevicePorts) -> [DevicePort] { ports.busiest(3) }

    /// Nil for a part that cannot fail, or that has no place.
    private func word(of part: DevicePart) -> String? {
        switch part {
        case .lastReply: lastReplies.word
        case .availability: uptime.word
        case .logs: logs.word
        case .alerts: alerts.word
        case .ports: ports.word
        case .measures: measures.word
        case .cameras: cameras.word
        case .busiest, .related, .facts: nil
        }
    }

    fileprivate func with(_ note: String) -> Self {
        DevicePage(
            device: device, note: note, site: site, lastReplies: lastReplies, logs: logs, alerts: alerts,
            answered: answered, uptime: uptime, ports: ports, portsNote: portsNote, measures: measures,
            cameras: cameras, links: links)
    }
}

/// The measure that is drawn, and its value at the chosen moment.
public struct MeasureView: Sendable {
    public let measure: DeviceMeasure
    public let range: TimeRange
    /// Nil without a measurement at the moment.
    public let sample: Sample?
    /// Nil without a measurement in all of the time.
    public let chart: ValueChart?
    /// Instead of a value or of the chart.
    public let message: String?
    public let isLoading: Bool
    public let failure: APIError?
}

extension DeviceScreen {
    /// Nil without a measure.
    public func measureView(_ context: RowContext) -> MeasureView? {
        guard let measure else { return nil }
        let samples = samples(of: measure, range) ?? []
        let window = TimeWindow(start: context.now - range.length, now: context.now)
        let chart = ValueChart(
            samples, in: window, bucket: range.step.seconds, whole: measure == .reply ? nil : 100)
        let sample = DeviceMeasure.sample(at: moment, in: samples, range)
        let state = measured[MeasureKey(source: measure.source, range: range)]?.state ?? .loading
        let failure: APIError? =
            switch state {
            case .failed(let error), .shown(_, let error?): error
            default: nil
            }
        let isLoading = state == .loading
        return MeasureView(
            measure: measure, range: range, sample: sample, chart: chart,
            message: isLoading || failure != nil && chart == nil
                ? nil
                : chart == nil ? "No measurements in this time." : sample?.value == nil ? "No measurement" : nil,
            isLoading: isLoading, failure: failure)
    }
}

extension Part where Value == [SRQLRow] {
    /// Nil without an answer, and empty for one without rows.
    fileprivate var answer: [SRQLRow]? { state == .empty ? [] : value }
}

extension APIError {
    fileprivate var isRefusal: Bool { if case .rejected = self { true } else { false } }
}
