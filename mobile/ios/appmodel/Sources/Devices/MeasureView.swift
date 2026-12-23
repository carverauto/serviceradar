import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing
import ServiceRadarExplore

/// Something measured over time, and its value at the chosen moment.
public struct MeasureView: Sendable {
    public let title: String
    /// The value with its unit.
    public let text: @Sendable (Double) -> String
    public let range: TimeRange
    /// Nil for the last measurement.
    public let moment: Date?
    /// "11:42", or "10 Jun, 11:42" for another day. Nil without a moment to name.
    public let time: String?
    /// Nil without a measurement at the moment.
    public let sample: Sample?
    /// Nil without a measurement in all of the time.
    public let chart: ValueChart?
    /// Instead of a value or of the chart.
    public let message: String?
    public let isLoading: Bool
    public let failure: APIError?

    /// `samples` are what is here of the answer in `state`. `whole` is as `ValueChart` has it.
    fileprivate init(
        _ title: String, _ samples: [Sample], _ state: PartState<[SRQLRow]>, _ range: TimeRange, at moment: Date?,
        whole: Double? = nil, _ context: RowContext, text: @escaping @Sendable (Double) -> String
    ) {
        self.title = title
        self.text = text
        self.range = range
        self.moment = moment
        let window = TimeWindow(start: context.now - range.length, now: context.now)
        chart = ValueChart(samples, in: window, bucket: range.step.seconds, whole: whole)
        sample = DeviceMeasure.sample(at: moment, in: samples, range)
        time = (moment ?? sample?.at).map(context.moment)
        isLoading = state == .loading
        failure =
            switch state {
            case .failed(let error), .shown(_, let error?): error
            default: nil
            }
        message =
            isLoading || failure != nil && chart == nil
            ? nil : chart == nil ? "No measurements in this time." : sample?.value == nil ? "No measurement" : nil
    }
}

extension DeviceScreen {
    /// Nil without a measure.
    public func measureView(_ context: RowContext) -> MeasureView? {
        guard let measure else { return nil }
        return MeasureView(
            measure.title, samples(of: measure, range) ?? [],
            measured[MeasureKey(source: measure.source, range: range)]?.state ?? .loading, range, at: moment,
            whole: measure == .reply ? nil : 100, context, text: measure.text)
    }
}

extension InterfaceScreen {
    /// Nil when nothing counts its traffic.
    public func trafficView(_ context: RowContext) -> MeasureView? {
        guard let traffic else { return nil }
        return MeasureView(
            direction.title, traffic.value.map(direction.samples) ?? [], traffic.state, range, at: moment, context,
            text: Traffic.text)
    }
}
