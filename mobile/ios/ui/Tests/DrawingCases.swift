import Foundation
import ServiceRadarDrawing
import Testing

/// A value of drawings.json. A wrong name or type ends the test that asks for it.
enum Case: Decodable, Sendable, CustomTestStringConvertible {
    case null
    case flag(Bool)
    case number(Double)
    case text(String)
    case list([Case])
    case object([String: Case])

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let flag = try? value.decode(Bool.self) {
            self = .flag(flag)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let text = try? value.decode(String.self) {
            self = .text(text)
        } else if let list = try? value.decode([Case].self) {
            self = .list(list)
        } else {
            self = .object(try value.decode([String: Case].self))
        }
    }

    static let all = try! JSONDecoder().decode(
        Case.self, from: Data(contentsOf: URL(fileURLWithPath: "design/drawings.json")))

    subscript(_ name: String) -> Case {
        guard case .object(let object) = self, let value = object[name] else { fatalError("no \(name)") }
        return value
    }

    subscript(_ index: Int) -> Case { list[index] }

    var list: [Case] { if case .list(let list) = self { list } else { fatalError("no list: \(self)") } }
    var text: String { if case .text(let text) = self { text } else { fatalError("no text: \(self)") } }
    var flag: Bool { if case .flag(let flag) = self { flag } else { fatalError("no flag: \(self)") } }
    var number: Double { optionalNumber ?? { fatalError("no number: \(self)") }() }
    var optionalNumber: Double? { if case .number(let number) = self { number } else { nil } }
    var int: Int { Int(number) }
    var numbers: [Double] { list.map(\.number) }
    /// Minutes after the start of the day of the cases.
    var time: Date { day + number * 60 }
    var optionalTime: Date? { optionalNumber.map { day + $0 * 60 } }
    var steps: [FailureStep] { list.map { FailureStep(at: $0[0].time, count: $0[1].int) } }
    var samples: [Sample] { list.map { Sample(at: $0[0].time, value: $0[1].optionalNumber) } }

    var testDescription: String {
        if case .object(let object) = self, case .text(let name) = object["name"] { name } else { "\(self)" }
    }
}

private let day = Date(timeIntervalSince1970: 1_768_435_200)

/// "01:40", in UTC.
func clock(_ at: Date) -> String {
    let minutes = Int(at.timeIntervalSince(day) / 60)
    return String(format: "%02d:%02d", minutes / 60, minutes % 60)
}

func isClose(_ found: [Double], _ expected: [Double]) -> Bool {
    found.count == expected.count && zip(found, expected).allSatisfy { abs($0 - $1) < 0.001 }
}

func isClose(_ found: [[Double]], _ expected: [[Double]]) -> Bool {
    found.count == expected.count && zip(found, expected).allSatisfy { isClose($0, $1) }
}

func numbers(_ places: [Place]) -> [[Double]] { places.map { [$0.x, $0.y] } }
