/// A place on a grid of `columns` columns, counted from 0. The limits are those of the web interface.
public struct PanelLayout: Decodable, Equatable, Sendable {
    public static let columns = 12

    public let x: Int
    public internal(set) var y: Int
    public let width: Int
    public let height: Int

    private enum CodingKeys: CodingKey { case x, y, w, h }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys, or missing: Int, in range: ClosedRange<Int>) -> Int {
            min(max((try? container.decode(Int.self, forKey: key)) ?? missing, range.lowerBound), range.upperBound)
        }
        x = value(.x, or: 0, in: 0...(Self.columns - 1))
        y = value(.y, or: 0, in: 0...1000)
        width = value(.w, or: Self.columns, in: 1...(Self.columns - x))
        height = value(.h, or: 4, in: 2...16)
    }

    func overlaps(_ other: PanelLayout) -> Bool {
        x < other.x + other.width && other.x < x + width && y < other.y + other.height && other.y < y + height
    }
}

extension [Panel] {
    /// The rows of a phone screen: one panel each, or two value panels that follow each other.
    public var phoneRows: [[Panel]] {
        var rows: [[Panel]] = []
        for panel in inReadingOrder {
            if panel.isValue, let last = rows.last, last.count == 1, last[0].isValue {
                rows[rows.count - 1].append(panel)
            } else {
                rows.append([panel])
            }
        }
        return rows
    }

    /// The authored grid of a tablet screen. A panel that would cover an earlier one moves down.
    public var tabletGrid: [Panel] {
        var placed: [Panel] = []
        for var panel in inReadingOrder {
            while let covered = placed.first(where: { $0.layout.overlaps(panel.layout) })?.layout {
                panel.layout.y = covered.y + covered.height
            }
            placed.append(panel)
        }
        return placed
    }

    /// Row by row, from left to right within a row, and in stored order at the same place.
    private var inReadingOrder: [Panel] {
        enumerated().sorted {
            ($0.element.layout.y, $0.element.layout.x, $0.offset) < (
                $1.element.layout.y, $1.element.layout.x, $1.offset
            )
        }.map(\.element)
    }
}
