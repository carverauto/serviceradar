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

    static let nothing = RecordedTime([])

    /// The recorded parts in order. Between them are gaps.
    public let parts: [Range<Date>]
    /// In order.
    private let blocks: [Block]
    /// The parts of each stream profile by itself, because a playlist has only one.
    private let runs: [Window]

    init(_ blocks: [Block]) {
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
            })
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
            })
    }
}
