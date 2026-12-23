import Foundation
import ServiceRadarDashboards
import ServiceRadarDrawing

/// What the server knows around an alert. A part that it does not have is empty.
public struct AlertFacts: Equatable, Sendable {
    /// More lines are in the list of logs.
    public static let mostLogs = 8

    public let time: AlertTime
    /// Of the device of the alert.
    public let uid: String?
    public var device: DeviceState?
    /// Reply times in milliseconds.
    public var replies: [Sample] = []
    public var metric: [Sample] = []
    /// Of the site of the device.
    public var site: DeviceCounts?
    /// The offline devices of the site, as far as they are known.
    public var offline: [DeviceState] = []
    /// Of these devices, this alert too.
    public var alerts: [Alert] = []
    /// The newest first.
    public var logs: [LogLine] = []
    /// There are more lines than these, so nothing can be counted.
    public var hasMoreLogs = false

    public init(time: AlertTime, uid: String?) {
        self.time = time
        self.uid = uid
    }

    /// The devices to ask about other alerts.
    public var uids: [String] {
        guard let uid else { return [] }
        let uids = offline.map(\.uid)
        return uids.contains(uid) ? uids : [uid] + uids
    }

    /// The device of the alert and those that stopped in the same first minute at its site.
    public var uidsOfLogs: [String] {
        guard let uid else { return [] }
        let first = offline.compactMap(\.changedAt).min().map(minute)
        let others = offline.filter { $0.uid != uid && first != nil && $0.changedAt.map(minute) == first }
        return [uid] + others.map(\.uid).prefix(4)
    }

    /// The answer to `replyTimes`, which the server has in nanoseconds.
    public static func replies(_ rows: [SRQLRow]) -> [Sample] {
        // One of the names, because they are measured in different ways.
        let series = AlertRow.replyMetrics.first { name in rows.contains { $0.text("series") == name } }
        return measured(rows.filter { $0.text("series") == series }).map { Sample(at: $0.at, value: $0.value / 1e6) }
    }

    public static func values(_ rows: [SRQLRow]) -> [Sample] {
        measured(rows).map { Sample(at: $0.at, value: $0.value) }
    }
}

/// The page of an alert.
public struct AlertPage: Equatable, Sendable {
    public struct Step: Equatable, Identifiable, Sendable {
        public let at: Date
        public let text: String
        /// The trouble that began here.
        public let trouble: Trouble?
        public var id: String { text }
    }

    public let title: String
    public let detail: String
    /// The measurement of the alert with its limit.
    public let limit: LimitDrawing?
    /// Its last value is the one of now.
    public let isLimitNow: Bool
    /// What else changed, on the same axis.
    public let score: TimeScore?
    /// The names and values of both.
    public let lanes: [ScoreLane]
    public let device: DeviceState?
    /// "12 of 31 devices are offline at Porto"
    public let site: String?
    public let others: [Alert]
    public let logs: [LogLine]
    /// The newest first.
    public let history: [Step]

    /// `me` is the email of the user.
    public init(_ alert: Alert, _ facts: AlertFacts?, me: String?, _ context: RowContext) {
        title = alert.title
        let device = facts?.device
        detail = Self.detail(alert, site: device?.site, me, context)
        self.device = device
        others = (facts?.alerts ?? []).filter { $0.id != alert.id }
        logs = Array((facts?.logs ?? []).prefix(AlertFacts.mostLogs))
        history = Self.history(alert, me, context)
        site = (alert.isUnresolved ? facts?.site : nil).flatMap { site in
            guard site.offline > 0, let name = device?.site else { return nil }
            let known = "\(context.formats.count(site.offline)) of \(context.formats.count(site.all)) devices"
            return "\(known) \(isOrAre(site.offline)) offline at \(name)"
        }
        guard let facts else {
            (limit, isLimitNow, score, lanes) = (nil, false, nil, [])
            return
        }
        let words = Lanes(alert: alert, facts: facts, context: context)
        limit = words.limit
        isLimitNow = facts.metric.last.map { facts.time.isNow($0.at) } ?? false
        lanes = words.measures + (words.metric.map { [$0] } ?? [])
        score = TimeScore(
            words.measures, from: facts.time.start, failedAt: words.failedAt, earlier: words.earlier,
            now: facts.time.end)
    }

    // MARK: Words

    private static func detail(_ alert: Alert, site: String?, _ me: String?, _ context: RowContext) -> String {
        let end = alert.status == .resolved ? alert.resolvedAt : nil
        let length = alert.raisedAt.map { lengthText(from: $0, to: end ?? context.now) }
        let place = [
            alert.severityWord, site.map { "at \($0)" },
            length.map { alert.status == .resolved ? "open for \($0)" : "for \($0)" },
        ].compactMap(\.self).joined(separator: ", ")
        return "\(place). \(state(alert, me, context))"
    }

    private static func state(_ alert: Alert, _ me: String?, _ context: RowContext) -> String {
        switch alert.status {
        case .resolved:
            let at = alert.resolvedAt.map { " at \(context.moment($0))" } ?? ""
            return person(alert.resolvedBy, me).map { "\($0) resolved it\(at)." } ?? "Resolved\(at)."
        case .suppressed, .other: return "\(alert.status.word)."
        case .pending, .escalated, .acknowledged:
            if let at = alert.escalatedAt, alert.waits(at: context.now) {
                return "Escalated at \(context.moment(at)), not acknowledged."
            }
            return alert.owner(me: me, context)
        }
    }

    /// Nil when it was not a person.
    private static func person(_ name: String?, _ me: String?) -> String? {
        name == "system" ? nil : name == me && me != nil ? "You" : name
    }

    private static func history(_ alert: Alert, _ me: String?, _ context: RowContext) -> [Step] {
        let count = alert.notifications
        func by(_ name: String?, _ word: String) -> String {
            person(name, me).map { "\($0) \(word) it" } ?? capitalized(word)
        }
        // In the order in which they happen, for times that are the same.
        let steps: [(Date?, String)] = [
            (alert.raisedAt, "Alert raised"),
            (count > 0 ? alert.lastNotificationAt : nil, count > 1 ? "Notified, \(count) times in all" : "Notified"),
            (alert.escalatedAt, "Escalated"),
            (alert.acknowledgedAt, by(alert.acknowledgedBy, "acknowledged")),
            (alert.resolvedAt, by(alert.resolvedBy, "resolved")),
        ]
        let trouble: Trouble? =
            switch alert.level {
            case .critical: .critical
            case .warning: .warning
            case .info: nil
            }
        return steps.enumerated().compactMap { index, step in
            step.0.map { Step(at: $0, text: step.1, trouble: index == 0 ? trouble : nil) }
        }
        .enumerated()
        .sorted { ($0.element.at, $0.offset) > ($1.element.at, $1.offset) }.map(\.element)
    }
}

/// The measures of an alert and what they say.
private struct Lanes {
    let alert: Alert
    let facts: AlertFacts
    let context: RowContext

    /// What the device does now is not part of an alert that is over.
    private var device: DeviceState? { alert.isUnresolved ? facts.device : nil }
    private var isOffline: Bool { device?.isOffline == true }

    /// When the device stopped answering, or else when the alert was raised.
    var failedAt: Date {
        let raised = alert.raisedAt ?? facts.time.start
        guard isOffline, let stopped = device?.changedAt else { return raised }
        return stopped > facts.time.start && stopped < facts.time.end ? stopped : raised
    }

    /// "3 ms", with its time when it is not the value of now.
    private func now(_ value: String, _ at: Date) -> String {
        facts.time.isNow(at) ? value : "\(value) at \(context.point(at))"
    }

    /// The last other alert before it.
    var earlier: TimeScore.Earlier? {
        let before = facts.alerts.compactMap { other -> (Date, String)? in
            guard other.id != alert.id, let at = other.raisedAt, at < failedAt, at > facts.time.start else {
                return nil
            }
            return (at, other.title)
        }
        return before.max { $0.0 < $1.0 }.map { TimeScore.Earlier(at: $0, what: $1) }
    }

    var measures: [ScoreLane] { [replies, offline, errors].compactMap(\.self) }

    private var replies: ScoreLane? {
        guard let last = facts.replies.last, let reply = last.value else { return nil }
        let value =
            isOffline
            ? "None" + (device?.changedAt.map { " for \(lengthText(from: $0, to: context.now))" } ?? "")
            : now("\(numberText((reply * 10).rounded() / 10)) ms", last.at)
        return ScoreLane(
            name: "Reply time", value: value, isFault: isOffline,
            values: .replies(facts.replies, lastReply: isOffline ? device?.changedAt ?? last.at : nil))
    }

    private var offline: ScoreLane? {
        let steps = facts.offline.compactMap(\.changedAt).map { FailureStep(at: $0, count: 1) }
        // Steps of only some of the devices would show a wrong number.
        guard let site = facts.site, let name = device?.site, site.offline > 0, steps.count == site.offline else {
            return nil
        }
        return ScoreLane(
            name: "Offline at \(name)",
            value: "\(context.formats.count(site.offline)) of \(context.formats.count(site.all))", isFault: true,
            values: .failures(steps))
    }

    private var errors: ScoreLane? {
        guard !facts.logs.isEmpty, !facts.hasMoreLogs else { return nil }
        let errors = facts.logs.filter { $0.level == .error }.map(\.at)
        let (start, step) = (facts.time.start, facts.time.step)
        let length = facts.time.end.timeIntervalSince(start)
        // Wide enough to be seen.
        let width = max(step, step * (length / 40 / step).rounded(.up))
        var counts = [Int](repeating: 0, count: max(1, Int((length / width).rounded(.up))))
        for at in errors {
            let place = Int(at.timeIntervalSince(start) / width)
            if counts.indices.contains(place) { counts[place] += 1 }
        }
        // The text says only the minute.
        let after = errors.count { minute(of: $0) >= minute(of: failedAt) }
        return ScoreLane(
            name: "Errors in the logs", value: context.formats.count(after), isFault: after > 0,
            values: .counts(
                counts.enumerated().map { FailureStep(at: start + Double($0) * width, count: $1) }, every: width))
    }

    // MARK: The measurement

    var limit: LimitDrawing? {
        LimitDrawing(
            facts.metric, limit: alert.limit.map { Limit($0.value, $0.isAbove ? .above : .below) },
            now: facts.time.end)
    }

    var metric: ScoreLane? {
        guard let name = alert.metric, let last = facts.metric.last, let value = last.value else { return nil }
        let limit = alert.limit.map { ", limit \(alert.metricText($0.value))" } ?? ""
        return ScoreLane(
            name: name, value: now(alert.metricText(value), last.at) + limit, values: .amounts(facts.metric))
    }
}

extension Alert {
    /// "88%" for a metric that says that it is a percentage.
    public func metricText(_ value: Double) -> String {
        numberText((value * 10).rounded() / 10) + (isPercent ? "%" : "")
    }

    var isPercent: Bool { row.text("metric_name")?.contains("percent") ?? false }
}
