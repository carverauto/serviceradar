import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// Everything there is to say about one row of a list.
public struct RecordView: Equatable, Sendable {
    public let title: String
    /// The row as its list shows it.
    public let summary: RowView
    /// Only those with a value.
    public let fields: [RowView.Field]
    /// `InstallationAddress.pageURL` makes it an address. Nil when the web interface has no page for it.
    public var webPath: String?
    public var deviceUID: String?
    public var traceID: String?
    /// When it happened.
    public var time: Date?

    init(
        title: String, summary: RowView, fields: [RowView.Field], webPath: String? = nil, deviceUID: String? = nil,
        traceID: String? = nil, time: Date? = nil
    ) {
        self.title = title
        self.summary = summary
        self.fields = fields
        self.webPath = webPath
        self.deviceUID = deviceUID
        self.traceID = traceID
        self.time = time
    }
}

/// A text that is too long to show at once. Nothing is cut without a button for the rest.
public struct LongText: Equatable, Sendable {
    public static let limit = 4000

    public let start: String
    public let isComplete: Bool

    public init(_ text: String) {
        start = String(text.prefix(Self.limit))
        isComplete = start.utf8.count == text.utf8.count
    }
}

extension ExploreList {
    /// The details of a log, an event, a metric or a flow, which are all in its row. The other lists have
    /// screens that ask for more.
    public func record(_ row: SRQLRow, _ context: RowContext) -> RecordView {
        var fields = FieldList(row, context)
        var webPath: String?
        switch self {
        case .logs:
            fields.addLog()
            webPath = row.text("id").flatMap { webPagePath("/logs", $0) }
        case .events:
            fields.addEvent()
            webPath = row.text("id").flatMap { webPagePath("/events", $0) }
        case .metrics: fields.addMetric()
        case .flows: fields.addFlow()
        case .devices, .traces, .alerts: break
        }
        let summary = view(of: row, context)
        return RecordView(
            title: summary.title, summary: summary, fields: fields.fields, webPath: webPath,
            deviceUID: self == .flows ? row.text("device_uid") : nil,
            traceID: self == .flows ? nil : row.text("trace_id").flatMap(Self.openTrace),
            time: row.time("timestamp") ?? row.time("time"))
    }

    /// The ID when there can be such a trace. Zeros stand for none.
    private static func openTrace(_ id: String) -> String? {
        isTraceID(id) && id.contains { $0 != "0" } ? id.lowercased() : nil
    }
}

extension FieldList {
    fileprivate mutating func addLog() {
        add("Message", field: "body")
        add("Time", time: "timestamp")
        add("Observed", time: "observed_timestamp")
        add("Severity", Mark.log(row).word)
        add("Service", field: "service_name")
        add("Version", field: "service_version")
        add("Source", field: "source")
        add("Source address", field: "source_ip")
        add("Event", field: "event_name")
        add("Scope", field: "scope_name")
        add("Attributes", field: "attributes")
        add("Resource", field: "resource_attributes")
        add("Trace", field: "trace_id")
        add("Span", field: "span_id")
        add("Log ID", field: "id")
    }

    fileprivate mutating func addEvent() {
        add("Message", field: "message")
        add("Time", time: "time")
        add("Severity", Mark.event(row).word)
        add("Activity", field: "activity_name")
        add("Status", field: "status")
        add("Status detail", field: "status_detail")
        add("Log", field: "log_name")
        add("Provider", field: "log_provider")
        add("Device", field: "device")
        add("Actor", field: "actor")
        add("Source endpoint", field: "src_endpoint")
        add("Destination endpoint", field: "dst_endpoint")
        add("Metadata", field: "metadata")
        add("Observables", field: "observables")
        add("Trace", field: "trace_id")
        add("Event ID", field: "id")
    }

    fileprivate mutating func addMetric() {
        add("Service", field: "service_name")
        add("Span", field: "span_name")
        add("Kind", field: "metric_type")
        add("Duration", row.number("duration_ms").map(durationText))
        add("Slow", row.bool("is_slow").map { $0 ? "Yes" : "No" })
        add("Route", field: "http_route")
        add("Method", field: "http_method")
        add("HTTP status", field: "http_status_code")
        add("gRPC service", field: "grpc_service")
        add("gRPC method", field: "grpc_method")
        add("gRPC status", field: "grpc_status_code")
        add("Time", time: "timestamp")
        add("Trace", field: "trace_id")
    }

    fileprivate mutating func addFlow() {
        add("Source", row.text("src_endpoint_ip") == nil ? nil : row.source)
        add("Destination", row.text("dst_endpoint_ip") == nil ? nil : row.destination)
        add("Protocol", field: "protocol_name")
        add("Application", field: "app")
        add("Service", field: "dst_service_label")
        add("Direction", field: "direction_label")
        add("Size", row.number("bytes_total").map(sizeText))
        add("Packets", field: "packets_total")
        add("Start", time: "start_time")
        add("End", time: "end_time")
        add("Seen by", field: "sampler_address")
        add("Process", field: "comm")
        add("Source AS", field: "src_as_number")
        add("Destination AS", field: "dst_as_number")
        add("Time", time: "time")
    }
}
