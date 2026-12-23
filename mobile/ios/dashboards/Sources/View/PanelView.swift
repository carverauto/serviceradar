import Foundation
import ServiceRadarCore

let noData = "No data"

/// What a panel shows now, apart from its title.
public struct PanelView: Equatable, Sendable {
    public enum Body: Equatable, Sendable {
        /// There is nothing to show yet.
        case empty
        case message(String)
        /// A kind this app cannot show. The browser can.
        case unsupported(String)
        case figure(Figure)
        case chart(LineChart)
        /// The description is what a screen reader says before the rows.
        case rows([RowView], description: String?)
        case map(MapView)
    }

    /// One value, with a meter or a trend when the panel has one.
    public struct Figure: Equatable, Sendable {
        public let text: String
        public let label: String?
        public var detail: String?
        public let status: Severity?
        public var meter: Meter?
        public var trend: LineChart?
    }

    /// Filled from 0 to 1. The description is what a screen reader says.
    public struct Meter: Equatable, Sendable {
        public let filled: Double
        public let description: String
    }

    public let body: Body
    /// A request is under way. The body stays as it is until the answer arrives.
    public let isLoading: Bool
    /// What the user must know about the data, such as that it is old or that a part is missing.
    public let notes: [String]
    public let canRetry: Bool

    /// `describe` tells the user why a request failed. A panel that was never loaded has no state.
    public init(_ state: OpenDashboard.PanelState?, _ formats: Formats, describe: (APIError) -> String) {
        isLoading = state?.isLoading ?? false
        let failure = state?.failure.map(describe)
        guard let state, let result = state.result else {
            body = failure.map(Body.message) ?? .empty
            notes = []
            canRetry = failure != nil
            return
        }
        body =
            if let error = result.error { .message(error.message) } else {
                result.data?.body(state, formats) ?? .message(noData)
            }
        let old = failure.map { "Data from \(formats.time(result.generatedAt)). \($0)" }
        let part = result.data?.isTruncated == true ? "Only a part of the data is shown." : nil
        var notes = [old, part].compactMap(\.self)
        if case .map(let map)? = result.data { notes += map.notes(state, formats, describe: describe) }
        self.notes = notes
        // Asking again changes nothing for the other errors.
        canRetry =
            failure != nil || result.error?.code == .queryFailed || state.layers.values.contains(where: \.canRetry)
    }
}

extension PanelData {
    fileprivate var isTruncated: Bool {
        switch self {
        case .series(let data): data.truncated
        case .categories(let data): data.truncated
        case .statusList(let data): data.truncated
        case .table(let data): data.truncated
        case .pivot(let data): data.truncated
        case .value, .gauge, .availability, .unsupported: false
        // Each layer says it by itself.
        case .map: false
        }
    }

    fileprivate func body(_ state: OpenDashboard.PanelState, _ formats: Formats) -> PanelView.Body {
        switch self {
        case .value(let data): .figure(data.figure(formats))
        case .gauge(let data): .figure(data.figure(formats))
        case .availability(let data): .figure(data.figure(formats))
        case .series(let data): LineChart(data, formats).map(PanelView.Body.chart) ?? .message(noData)
        case .categories(let data): Self.list(data.rowViews, description: data.summary)
        case .statusList(let data): Self.list(data.rowViews)
        case .table(let data): Self.list(data.rowViews(formats))
        case .pivot(let data): Self.list(data.rowViews(formats))
        case .map(let data): data.body(state, formats)
        case .unsupported(let kind): .unsupported("This app cannot show a panel of the type \"\(kind)\" yet.")
        }
    }

    private static func list(_ rows: [RowView], description: String? = nil) -> PanelView.Body {
        rows.isEmpty ? .message(noData) : .rows(rows, description: description)
    }
}

extension ValueData {
    fileprivate func figure(_ formats: Formats) -> PanelView.Figure {
        // The text says why when there is no value.
        PanelView.Figure(
            text: value == nil ? text : withUnit(text, unit), label: label, status: severity,
            trend: trend.flatMap { LineChart(trend: $0, unit: unit, formats) })
    }
}

extension GaugeData {
    fileprivate func figure(_ formats: Formats) -> PanelView.Figure {
        let shown = value == nil ? text : withUnit(text, unit)
        let (least, most) = (withUnit(numberText(min), unit), withUnit(numberText(max), unit))
        return PanelView.Figure(
            text: shown, label: label, detail: "\(least) to \(most)", status: severity,
            meter: fraction.map {
                PanelView.Meter(filled: $0, description: "Gauge at \(shown), from \(least) to \(most).")
            },
            // Of values that need not be percentages, so without the unit of the gauge.
            trend: trend.flatMap { LineChart(trend: $0, unit: nil, formats) })
    }
}

extension AvailabilityData {
    fileprivate func figure(_ formats: Formats) -> PanelView.Figure {
        var detail: String?
        if let available, let total { detail = "\(numberText(available)) of \(numberText(total))" }
        return PanelView.Figure(
            text: text, label: label, detail: detail, status: severity,
            meter: ratio.map {
                PanelView.Meter(
                    filled: min(max($0, 0), 1), description: "Availability \(text), from 0% to 100%.")
            },
            trend: trend.flatMap { LineChart(trend: $0, unit: nil, formats) })
    }
}
