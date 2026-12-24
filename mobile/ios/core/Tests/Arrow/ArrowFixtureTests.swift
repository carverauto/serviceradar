import Foundation
import ServiceRadarCore
import Testing

/// Files written by the server's own encoder, each with a JSON file that says what is in it.
@Suite struct ArrowFixtureTests {
    struct Expected: Decodable {
        struct Column: Decodable {
            let name: String
            let type: String
        }
        let columns: [Column]
        let rows: [[JSONValue]]
    }

    static let names = ProcessInfo.processInfo.environment["ARROW_FIXTURES", default: ""]
        .split(separator: " ").filter { $0.hasSuffix(".arrow") }.map { String($0.dropLast(".arrow".count)) }

    @Test func thereAreFixtures() {
        #expect(!Self.names.isEmpty)
    }

    @Test(arguments: names)
    func readsWhatTheServerWrote(name: String) throws {
        let table = try ArrowTable(file: Data(contentsOf: URL(filePath: name + ".arrow")))
        let expected = try JSONDecoder().decode(Expected.self, from: Data(contentsOf: URL(filePath: name + ".json")))

        #expect(table.columnNames == expected.columns.map(\.name))
        #expect(table.columnNames.compactMap { table[$0] }.map(typeName) == expected.columns.map(\.type))
        let rows = expected.rows.map { row in
            zip(row, expected.columns).map { value, column -> JSONValue in
                // JSON does not tell 3.0 from 3.
                guard column.type == "Float64", case .integer(let integer) = value else { return value }
                return .number(Double(integer))
            }
        }
        #expect(table.values() == rows)
    }

    private func typeName(_ column: ArrowColumn) -> String {
        switch column {
        case .boolean: "Boolean"
        case .integer: "Int64"
        case .number: "Float64"
        case .text: "Utf8"
        }
    }
}
