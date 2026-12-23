import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// What a missing value is shown as where something must stand.
let noValue = "-"

extension SRQLRow {
    /// A value as text. Nil when it is absent, null or empty.
    func text(_ name: String) -> String? {
        switch self[name] ?? .null {
        case .null, .string(""): nil
        case .string(let text): text
        case .bool(let value): value ? "true" : "false"
        case .integer(let value): "\(value)"
        case .number(let value): Int64(exactly: value).map { "\($0)" } ?? "\(value)"
        case .array, .object: nil
        }
    }

    /// Decimal numbers arrive as text.
    func number(_ name: String) -> Double? {
        let value: Double? =
            switch self[name] ?? .null {
            case .integer(let value): Double(value)
            case .number(let value): value
            case .string(let text): Double(text)
            default: nil
            }
        return value.flatMap { $0.isFinite ? $0 : nil }
    }

    /// Exact also for a time in nanoseconds.
    func integer(_ name: String) -> Int64? {
        switch self[name] ?? .null {
        case .integer(let value): value
        case .number(let value): Int64(exactly: value)
        case .string(let text): Int64(text)
        default: nil
        }
    }

    func bool(_ name: String) -> Bool? {
        switch self[name] ?? .null {
        case .bool(let value): value
        case .string("true"): true
        case .string("false"): false
        default: nil
        }
    }

    func time(_ name: String) -> Date? { text(name).flatMap(Date.init(serverText:)) }

    /// The first name that has a value.
    func first(_ names: String...) -> String? { names.lazy.compactMap { text($0) }.first }

    func object(_ name: String) -> SRQLRow {
        if case .object(let fields)? = self[name] { fields } else { [:] }
    }
}

/// How times are written, and what time it is.
public struct RowContext: Sendable {
    public let formats: Formats
    public let now: Date

    public init(formats: Formats, now: Date) {
        self.formats = formats
        self.now = now
    }

    func time(_ name: String, of row: SRQLRow) -> String? { row.text(name).map(formats.dateTime) }
}

/// A word for a state. The severity gives it a symbol and a color. Without one it stands plain.
struct Mark: Equatable, Sendable {
    static let unknown = Mark(.unknown, "Unknown")

    let severity: Severity?
    let word: String

    init(_ severity: Severity? = nil, _ word: String) {
        self.severity = severity
        self.word = word
    }
}

extension RowView {
    /// A row whose second line has the parts that are there.
    init(_ title: String?, _ parts: [String?], mark: Mark? = nil) {
        let parts = parts.compactMap(\.self)
        self.init(
            title: title ?? noValue, detail: parts.isEmpty ? nil : parts.joined(separator: ", "), value: mark?.word,
            status: mark?.severity)
    }
}

/// The parts of a detail screen that have a value.
struct FieldList {
    let row: SRQLRow
    let context: RowContext
    private(set) var fields: [RowView.Field] = []

    init(_ row: SRQLRow, _ context: RowContext) {
        self.row = row
        self.context = context
    }

    mutating func add(_ label: String, _ value: String?) {
        if let value, !value.isEmpty { fields.append(.init(label: label, value: value)) }
    }

    /// Text and numbers as they are, and objects as JSON. An empty object says nothing.
    mutating func add(_ label: String, field: String) {
        switch row[field] ?? .null {
        case .array([]), .object([:]): break
        case .array, .object: add(label, row[field]?.json)
        case .bool(let value): add(label, value ? "Yes" : "No")
        default: add(label, row.text(field))
        }
    }

    mutating func add(_ label: String, time: String) { add(label, context.time(time, of: row)) }
}

func durationText(milliseconds: Double) -> String {
    milliseconds < 1000 ? "\(numberText(milliseconds)) ms" : "\(numberText(milliseconds / 1000)) s"
}

/// An address with its port, as in "192.0.2.10:443" and "[2001:db8::1]:443".
func endpoint(_ address: String?, _ port: Int64?) -> String {
    guard let address else { return noValue }
    guard let port else { return address }
    return ExploreList.isIPv6(address) ? "[\(address)]:\(port)" : "\(address):\(port)"
}

/// The first line that says something.
func firstLine(_ text: String) -> String? {
    // Not split as a whole, because a log can be long.
    var rest = text[...]
    while !rest.isEmpty {
        let line = rest.prefix { !$0.isNewline }
        let words = line.trimmingCharacters(in: .whitespaces)
        if !words.isEmpty { return words }
        rest = rest[line.endIndex...].dropFirst()
    }
    return nil
}
