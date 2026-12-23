import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// A row of a list, and what it is made from.
public struct ExploreRow: Identifiable, Sendable {
    /// What the row is about. Nil when the row does not say it.
    public let key: String?
    /// Unique in its list.
    public let id: String
    public let source: SRQLRow
    fileprivate let context: RowContext
    fileprivate let view: @Sendable (SRQLRow, RowContext) -> RowView

    /// Written each time, so that a long list costs only the rows on the screen.
    public var row: RowView { view(source, context) }
}

/// Builds the rows of a list from its pages.
///
/// The pages count from the newest row, so new rows push old ones to the next page. A row that is
/// already in the list is left out. One without a key is always shown.
public struct RowPages: Sendable {
    let key: @Sendable (SRQLRow) -> String?
    let view: @Sendable (SRQLRow, RowContext) -> RowView

    init(
        key: @escaping @Sendable (SRQLRow) -> String?, view: @escaping @Sendable (SRQLRow, RowContext) -> RowView
    ) {
        self.key = key
        self.view = view
    }

    public func rows(_ pages: [SRQLResult], _ context: RowContext) -> [ExploreRow] {
        rows(pages.flatMap(\.rows), context)
    }

    public func rows(_ all: [SRQLRow], _ context: RowContext) -> [ExploreRow] {
        var known: Set<String> = []
        var unnamed = 0
        return all.compactMap { source in
            let key = key(source)
            if let key {
                guard known.insert(key).inserted else { return nil }
            } else {
                unnamed += 1
            }
            return ExploreRow(
                key: key, id: key.map { "key \($0)" } ?? "row \(unnamed)", source: source, context: context, view: view)
        }
    }
}

extension ExploreList {
    public var pages: RowPages { RowPages(key: { key(of: $0) }, view: { view(of: $0, $1) }) }

    func key(of row: SRQLRow) -> String? {
        switch self {
        case .devices: row.text("uid")
        case .logs, .events, .flows, .alerts: row.text("id")
        case .traces: row.text("trace_id")
        // One span can give several metrics.
        case .metrics: row.text("span_id").map { "\($0) \(row.text("metric_type") ?? "")" }
        }
    }

    /// One row of the list.
    public func view(of row: SRQLRow, _ context: RowContext) -> RowView {
        switch self {
        case .devices: .device(row)
        case .alerts: Alert(row).view(context)
        case .logs: .log(row, context)
        case .events: .event(row, context)
        case .traces: .trace(row, context)
        case .metrics: .metric(row, context)
        case .flows: .flow(row, context)
        }
    }
}

extension RowView {
    fileprivate static func device(_ row: SRQLRow) -> Self {
        let title = row.first("hostname", "name", "ip", "uid")
        let address = row.text("ip")
        return Self(
            title, [address == title ? nil : address, row.text("device_type"), row.text("vendor_name")],
            mark: .availability(row.text("availability_state")))
    }

    fileprivate static func log(_ row: SRQLRow, _ context: RowContext) -> Self {
        Self(
            row.text("body").flatMap(firstLine) ?? row.text("event_name"),
            [context.time("timestamp", of: row), row.first("service_name", "source")], mark: .log(row))
    }

    fileprivate static func event(_ row: SRQLRow, _ context: RowContext) -> Self {
        Self(
            row.text("message").flatMap(firstLine) ?? row.text("activity_name"),
            [context.time("time", of: row), row.first("log_provider", "log_name")], mark: .event(row))
    }

    fileprivate static func trace(_ row: SRQLRow, _ context: RowContext) -> Self {
        Self(
            row.first("root_span_name", "trace_id"),
            [
                context.time("timestamp", of: row), row.text("root_service_name"),
                row.number("duration_ms").map(durationText),
            ], mark: .trace(row))
    }

    fileprivate static func metric(_ row: SRQLRow, _ context: RowContext) -> Self {
        let request = [row.text("http_method"), row.text("http_route")].compactMap(\.self).joined(separator: " ")
        let duration = row.number("duration_ms").map(durationText)
        let isSlow = row.bool("is_slow") == true
        return Self(
            request.isEmpty ? row.first("span_name", "metric_type") : request,
            [context.time("timestamp", of: row), row.text("service_name")],
            mark: isSlow ? Mark(.warning, duration ?? "Slow") : duration.map { Mark(nil, $0) })
    }

    fileprivate static func flow(_ row: SRQLRow, _ context: RowContext) -> Self {
        let app = row.text("app")
        return Self(
            "\(row.source) to \(row.destination)",
            [context.time("time", of: row), row.text("protocol_name"), app == "unknown" ? nil : app],
            mark: row.number("bytes_total").map { Mark(nil, sizeText($0)) })
    }
}

extension SRQLRow {
    var source: String { endpoint(text("src_endpoint_ip"), integer("src_endpoint_port")) }
    var destination: String { endpoint(text("dst_endpoint_ip"), integer("dst_endpoint_port")) }
}

extension Mark {
    static func availability(_ state: String?) -> Self {
        switch state {
        case "available": Self(.ok, "Online")
        case "unavailable": Self(.critical, "Offline")
        default: .unknown
        }
    }

    static func log(_ row: SRQLRow) -> Self {
        var word = row.text("severity_text")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if word.hasPrefix("severity_number_") { word.removeFirst("severity_number_".count) }
        while word.last?.isNumber == true { word.removeLast() }
        if word.isEmpty {
            switch row.integer("severity_number") {
            case (1...8)?: word = "debug"
            case (9...12)?: word = "info"
            case (13...16)?: word = "warn"
            case (17...20)?: word = "error"
            case (21...24)?: word = "fatal"
            default: return .unknown
            }
        }
        let severity: Severity? =
            switch word {
            case "fatal", "emergency", "alert", "error", "err", "critical": .critical
            case "warn", "warning": .warning
            default: nil
            }
        return Self(severity, ["warn": "Warning", "err": "Error"][word] ?? capitalized(word))
    }

    static func event(_ row: SRQLRow) -> Self {
        switch row.integer("severity_id") {
        case 0: .unknown
        case 1: Self(nil, "Informational")
        case 2: Self(nil, "Low")
        case 3: Self(.warning, "Medium")
        case 4: Self(.critical, "High")
        case 5: Self(.critical, "Critical")
        case 6: Self(.critical, "Fatal")
        default: row.text("severity").map { Self(nil, $0) } ?? .unknown
        }
    }

    /// The errors of a trace, or how many spans it has.
    static func trace(_ row: SRQLRow) -> Self? {
        if let errors = row.integer("error_count"), errors > 0 {
            return Self(.critical, errors == 1 ? "1 error" : "\(errors) errors")
        }
        return row.integer("span_count").map { Self(nil, $0 == 1 ? "1 span" : "\($0) spans") }
    }
}
