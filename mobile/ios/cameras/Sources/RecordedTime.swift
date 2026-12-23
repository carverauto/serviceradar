import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// When a camera was recorded in some time, from the server's blocks.
public struct RecordedTime: ServerDocument, Equatable {
    /// So much can be missing between two blocks before it counts as a gap.
    static let tolerance: TimeInterval = 1
    static let longestWindow: TimeInterval = 600

    struct Block: Equatable, Sendable {
        let id: String
        let time: Range<Date>
        let profile: String?
    }

    /// What is played with one ticket.
    struct Window: Equatable, Sendable {
        let time: Range<Date>
        let profile: String?
    }

    /// What the server says about time without a recording.
    struct Reason: Equatable, Sendable {
        let start: Date
        /// Nil while it goes on.
        let end: Date?
        let code: String?
    }

    static let nothing = RecordedTime([])

    /// The recorded parts in order. Between them are gaps.
    public let parts: [Range<Date>]
    /// In order.
    private let blocks: [Block]
    /// The parts of each stream profile by itself, because a playlist has only one.
    private let runs: [Window]
    private let reasons: [Reason]

    init(_ blocks: [Block], reasons: [Reason] = []) {
        self.reasons = reasons
        self.blocks = blocks.sorted { $0.time.lowerBound < $1.time.lowerBound }
        parts = Self.merged(self.blocks.map(\.time))
        runs = Dictionary(grouping: self.blocks, by: \.profile).flatMap { profile, blocks in
            Self.merged(blocks.map(\.time)).map { Window(time: $0, profile: profile) }
        }
    }

    /// Times in the order of their starts, joined where nothing is missing between them.
    private static func merged(_ times: [Range<Date>]) -> [Range<Date>] {
        times.reduce(into: []) { parts, time in
            if let last = parts.last, time.lowerBound <= last.upperBound + tolerance {
                parts[parts.count - 1] = last.lowerBound..<max(last.upperBound, time.upperBound)
            } else {
                parts.append(time)
            }
        }
    }

    /// Without what lies outside of a time, such as the rest of a block that goes on after midnight.
    func within(_ time: Range<Date>) -> RecordedTime {
        RecordedTime(
            blocks.compactMap { block in
                let part = block.time.clamped(to: time)
                return part.isEmpty ? nil : Block(id: block.id, time: part, profile: block.profile)
            }, reasons: reasons)
    }

    /// In a day: the time between two parts, and what the server reports before the first and after the last one. One
    /// that goes on ends at `now`.
    func gaps(of day: Range<Date>, now: Date) -> [RecordingGap] {
        guard let first = parts.first, let last = parts.last else { return [] }
        let between = zip(parts, parts.dropFirst()).map { $0.upperBound..<$1.lowerBound }
        let before = reported(day.lowerBound, first.lowerBound)
        let after = reported(last.upperBound, min(now, day.upperBound))
        let goesOn = day.contains(now) && reasons.contains { $0.end == nil }
        return (before + between + after).enumerated().map { index, time in
            let isOpen = goesOn && index == before.count + between.count + after.count - 1 && !after.isEmpty
            return RecordingGap(start: time.lowerBound, end: time.upperBound, isOpen: isOpen, code: reason(time))
        }
    }

    /// The times with a report between the parts and an end of the day, joined where they touch.
    private func reported(_ start: Date, _ end: Date) -> [Range<Date>] {
        guard start < end else { return [] }
        let times = reasons.compactMap { report -> Range<Date>? in
            let (from, to) = (max(report.start, start), min(report.end ?? end, end))
            return from < to ? from..<to : nil
        }
        return Self.merged(times.sorted { $0.lowerBound < $1.lowerBound })
    }

    /// Nil unless the server has reports with the same word for all of this time.
    private func reason(_ gap: Range<Date>) -> String? {
        let found = reasons.filter { $0.start < gap.upperBound && $0.end ?? .distantFuture > gap.lowerBound }
            .sorted { $0.start < $1.start }
        var known = gap.lowerBound
        for report in found where report.start <= known + Self.tolerance {
            known = max(known, report.end ?? .distantFuture)
        }
        let codes = Set(found.map(\.code))
        return codes.count == 1 && known + Self.tolerance >= gap.upperBound ? codes.first ?? nil : nil
    }

    /// The part that has a time in it.
    func part(at time: Date) -> Range<Date>? { parts.first { $0.contains(time) } }

    func start(after time: Date) -> Date? { parts.first { $0.lowerBound > time }?.lowerBound }

    /// Where the part before the one at a time starts.
    func start(before time: Date) -> Date? {
        let current = part(at: time)?.lowerBound ?? time
        return parts.last { $0.lowerBound < current }?.lowerBound
    }

    /// What to play from a time on. Nil when nothing was recorded then. The same profile goes on as long as it
    /// can.
    func window(from time: Date, profile: String? = nil) -> Window? {
        let runs = runs.filter { $0.time.contains(time) }
        guard
            let run = runs.first(where: { $0.profile == profile })
                ?? runs.max(by: { ($0.time.upperBound, $0.profile ?? "") < ($1.time.upperBound, $1.profile ?? "") })
        else { return nil }
        return Window(
            time: time..<min(run.time.upperBound, time + Self.longestWindow), profile: run.profile)
    }

    /// The block whose thumbnail shows a time.
    func block(at time: Date) -> String? { blocks.last { $0.time.contains(time) }?.id }
}

extension RecordedTime {
    private enum CodingKeys: CodingKey { case data }

    private struct Fields: Decodable {
        let blocks: LenientList<Entry>
        let gaps: LenientList<Gap>?
    }

    private struct Gap: Decodable {
        let startUs: Int64
        let endUs: Int64?
        let isOpen: Bool?
        let reason: String?

        private enum CodingKeys: String, CodingKey {
            case startUs, endUs, reason
            case isOpen = "open?"
        }
    }

    private struct Entry: Decodable {
        let id: String
        let timelineStartUs: Int64
        let timelineEndUs: Int64
        let streamProfileId: String?
        let isPlayable: Bool?

        private enum CodingKeys: String, CodingKey {
            case id, timelineStartUs, timelineEndUs, streamProfileId
            case isPlayable = "playable?"
        }
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self).decode(Fields.self, forKey: .data)
        self.init(
            fields.blocks.wrappedValue.compactMap { entry in
                let (start, end) = (Date(micros: entry.timelineStartUs), Date(micros: entry.timelineEndUs))
                guard entry.isPlayable == true, start < end else { return nil }
                return Block(id: entry.id, time: start..<end, profile: entry.streamProfileId)
            },
            reasons: (fields.gaps?.wrappedValue ?? []).compactMap { gap in
                let end = gap.isOpen == true ? nil : gap.endUs.map(Date.init(micros:))
                guard gap.isOpen == true || end != nil else { return nil }
                return Reason(start: Date(micros: gap.startUs), end: end, code: gap.reason)
            })
    }
}
