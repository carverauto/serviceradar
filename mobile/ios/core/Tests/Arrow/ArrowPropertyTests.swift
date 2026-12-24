import Foundation
import PropertyBased
import ServiceRadarCore
import Testing

@Suite struct ArrowPropertyTests {
    /// One row of the test table; every value may be null.
    struct Row: Sendable {
        let flag: Bool?
        let count: Int64?
        let size: Double?
        let name: String?
    }

    static let character = Gen.uint32(in: 0...0x10FFFF).map { Unicode.Scalar($0).map(Character.init) ?? "?" }

    static let rows = zip(
        Gen.bool.optional(), Gen.int64().optional(), Gen.uint64().map(Double.init(bitPattern:)).optional(),
        character.string(of: 0...6).optional()
    ).map(Row.init).array(of: 0...40)

    @Test func readsBackWhatWasWritten() async {
        await propertyCheck(input: Self.rows) { rows in
            let table = try ArrowTable(file: Self.writer(rows).file())
            #expect(table.columnNames == ["flag", "count", "size", "name"])
            #expect(table.rowCount == rows.count)
            guard case .boolean(let flags)? = table["flag"], case .integer(let counts)? = table["count"],
                case .number(let sizes)? = table["size"], case .text(let names)? = table["name"]
            else {
                Issue.record("a column has another type")
                return
            }
            for (index, row) in rows.enumerated() {
                #expect(flags[index] == row.flag)
                #expect(counts[index] == row.count)
                // Compared as bits, because NaN is not equal to itself.
                #expect(sizes[index]?.bitPattern == row.size?.bitPattern)
                #expect(names[index] == row.name)
                #expect(sizes.isNull(index) == (row.size == nil) && names.isNull(index) == (row.name == nil))
            }
        }
    }

    @Test func survivesChangedBytes() async {
        let changes = zip(Gen.int(in: 0..<100_000), Gen.uint8()).array(of: 1...4)
        let outcomes = Outcomes()
        await propertyCheck(count: 3000, input: Self.rows, changes) { rows, changes in
            var file = Self.writer(rows).file()
            for (position, byte) in changes { file[position % file.count] = byte }
            do throws(ArrowError) {
                let table = try ArrowTable(file: file)
                #expect(table.values().count == table.rowCount)
                await outcomes.add(read: true)
            } catch {
                await outcomes.add(read: false)
            }
        }
        #expect(await outcomes.read > 100)
        #expect(await outcomes.refused > 100)
    }

    private static func writer(_ rows: [Row]) -> ArrowWriter {
        ArrowWriter(
            .init("flag", booleans: rows.map(\.flag)), .init("count", integers: rows.map(\.count)),
            .init("size", numbers: rows.map(\.size)), .init("name", texts: rows.map(\.name)))
    }

    private actor Outcomes {
        private(set) var read = 0
        private(set) var refused = 0

        func add(read isRead: Bool) {
            if isRead { read += 1 } else { refused += 1 }
        }
    }
}
