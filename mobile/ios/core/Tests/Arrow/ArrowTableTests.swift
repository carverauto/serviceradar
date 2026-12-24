import Foundation
import ServiceRadarCore
import Testing

@Suite struct ArrowTableTests {
    typealias Column = ArrowWriter.Column

    @Test(arguments: [
        (
            ArrowWriter(
                Column("seen", type: (10, [.number(Int16(2))]), valid: [true], values: [littleEndian(Int64(1))])),
            "column \"seen\" has the type Timestamp"
        ),
        (
            ArrowWriter(
                Column("n", type: (2, [.number(Int32(32)), .number([1])]), valid: [true], values: [[1, 0, 0, 0]])),
            "column \"n\" has the type Int32"
        ),
        (
            ArrowWriter(Column("n", type: (2, [.number(Int32(64))]), valid: [true], values: [littleEndian(UInt64(1))])),
            "column \"n\" has the type UInt64"
        ),
        (
            ArrowWriter(Column("x", type: (3, [.number(Int16(1))]), valid: [true], values: [[0, 0, 0, 0]])),
            "column \"x\" has the type Float32"
        ),
        (ArrowWriter(Column("tags", type: (12, []), valid: [true], values: [])), "column \"tags\" has the type List"),
        (
            ArrowWriter(Column("later", type: (99, []), valid: [true], values: [])),
            "column \"later\" has the type type 99"
        ),
        (writer { $0.columns[0].dictionary = .table([]) }, "column \"name\" uses a dictionary"),
        (writer { $0.compression = .table([]) }, "compression"),
        (writer { $0.bigEndian = true }, "big endian values"),
        (writer { $0.version = 3 }, "metadata version V4 instead of V5"),
        (writer { $0.batches = 0 }, "0 record batches instead of one"),
        (writer { $0.batches = 2 }, "2 record batches instead of one"),
        (writer { $0.columns.append($0.columns[0]) }, "two columns are named \"name\""),
        (writer { $0.columns[0].name = String(repeating: "n", count: 1025) }, "a column name of 1025 bytes"),
        (ArrowWriter((0..<65).map { Column("c\($0)", booleans: [true]) }), "65 columns, the limit is 64"),
        (ArrowWriter(Column("ok", booleans: Array(repeating: true, count: 20_001))), "20001 rows, the limit is 20000"),
    ])
    func saysWhatIsUnsupported(writer: ArrowWriter, reason: String) {
        #expect(throws: ArrowError.unsupported(reason)) { try ArrowTable(file: writer.file()) }
    }

    @Test func refusesAFileOverTheSizeLimit() {
        #expect(throws: ArrowError.unsupported("33554433 bytes, the limit is 33554432")) {
            try ArrowTable(file: Data(count: 32 * 1024 * 1024 + 1))
        }
    }

    @Test func readsAFileAtTheLimits() throws {
        let rows = (0..<20_000).map { $0 % 3 == 0 ? nil : Double($0) }
        let table = try ArrowTable(file: ArrowWriter((0..<64).map { Column("c\($0)", numbers: rows) }).file())
        #expect(table.rowCount == 20_000)
        #expect(table.columnNames.count == 64)
        guard case .number(let last)? = table["c63"] else {
            Issue.record("the last column should have numbers")
            return
        }
        #expect((0..<20_000).map { last[$0] } == rows)
        #expect(last.isNull(0) && !last.isNull(1))
    }

    // Buffers of the writer below: 0 to 2 are the bitmap, offsets and text of "name", 3 and 4 the
    // bitmap and numbers of "size". The body has 72 bytes.
    @Test(
        arguments: [
            (2, 72, 1), (2, 73, 0), (2, -1, 1), (2, 0, -1), (2, 0, 73), (2, .max, 1), (2, 1, .max), (2, .max, .max),
            (2, .min, 8), (4, .min, .min), (4, 64, 24), (4, 1 << 32, 24),
            // Inside the body, but too short for three rows.
            (0, 0, 0), (1, 8, 15), (1, 8, 0), (4, 48, 23), (4, 48, 0),
        ] as [(Int, Int64, Int64)])
    func refusesBuffersThatDoNotHoldTheRows(buffer: Int, offset: Int64, length: Int64) {
        expectDamaged(Self.writer { $0.place = (buffer, offset, length) })
    }

    @Test(
        arguments: [
            (.max, 8, 8), (.min, 8, 8), (-8, 8, 8), (8, -1, 8), (8, .max, 8), (8, .min, 8), (8, 0, 8),
            (8, 16, .max), (8, 16, .min), (.max, .max, .max),
        ] as [(Int64, Int32, Int64)])
    func refusesARecordBatchThatIsNotThere(offset: Int64, metadata: Int32, body: Int64) {
        expectDamaged(Self.writer { $0.block = (offset, metadata, body) })
    }

    @Test(
        arguments: [
            [0, 6, 5, 5], [-1, 0, 6, 11], [0, 6, 6, 12], [0, 6, 6, .max], [0, .min, 6, 11],
        ] as [[Int32]])
    func refusesTextOffsetsThatGoBackOrOut(offsets: [Int32]) {
        expectDamaged(Self.writer { $0.columns[0].buffers[1] = offsets.flatMap(littleEndian) })
    }

    @Test(arguments: [
        writer { $0.rows = 4 }, writer { $0.rows = 2 }, writer { $0.rows = -1 }, writer { $0.rows = .min },
        writer { $0.columns[1].rows = 2 },
        writer { $0.columns[0].buffers.removeLast() },
        writer { $0.columns[0].buffers.append([]) },
        writer { $0.messageKind = 1 },
        // Null values, but not which.
        writer { $0.columns[1].nulls = 1 },
    ])
    func refusesColumnsThatDoNotMatchTheBatch(writer: ArrowWriter) {
        expectDamaged(writer)
    }

    @Test(arguments: ["ARROW1", "ARROW1\0\0ARROW1"])
    func refusesAFileTooShortForItsFrame(text: String) {
        #expect(throws: ArrowError.damaged("not an Arrow file")) { try ArrowTable(file: Data(text.utf8)) }
    }

    @Test func refusesEveryShortenedFile() {
        let file = Self.writer { _ in }.file()
        for count in 0..<file.count {
            #expect(throws: ArrowError.self) { try ArrowTable(file: file.prefix(count)) }
        }
    }

    @Test func readsTextThatDoesNotStartAtZeroAndRepairsIt() throws {
        let writer = Self.writer {
            $0.columns[0].buffers[1] = [2, 6, 6, 11].flatMap { littleEndian(Int32($0)) }
            $0.columns[0].buffers[2][8] = 0xFF
        }
        #expect(
            try ArrowTable(file: writer.file()).values().map(\.first) == [
                .string("TE01"), .null, .string("SI\u{FFFD}E0"),
            ])
    }

    @Test func readsAColumnWithoutRowsOrOffsets() throws {
        var column = Column("name", texts: [])
        column.buffers[1] = []
        #expect(try ArrowTable(file: ArrowWriter(column).file()).rowCount == 0)
    }

    static func writer(_ change: (inout ArrowWriter) -> Void) -> ArrowWriter {
        var writer = ArrowWriter(
            Column("name", texts: ["SITE01", nil, "SITE0"]), Column("size", numbers: [1, 2.5, -3]))
        change(&writer)
        return writer
    }

    private func expectDamaged(_ writer: ArrowWriter, sourceLocation: SourceLocation = #_sourceLocation) {
        do throws(ArrowError) {
            let table = try ArrowTable(file: writer.file())
            Issue.record("read \(table.values())", sourceLocation: sourceLocation)
        } catch {
            guard case .damaged = error else {
                Issue.record("\(error)", sourceLocation: sourceLocation)
                return
            }
        }
    }
}
