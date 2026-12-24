import Foundation

/// The part of the Arrow file format that ServiceRadar sends for a map layer: one record batch,
/// uncompressed, with Boolean, Int64, Float64 and UTF-8 columns. The field numbers below are
/// from File.fbs, Message.fbs and Schema.fbs of https://github.com/apache/arrow/tree/main/format.
struct ArrowFile {
    private static let maximumColumns = 64
    private static let maximumRows = 20_000
    /// Names can overlap in the file, so without a limit a small file could fill the memory.
    private static let maximumNameBytes = 1024
    private static let magic = Array("ARROW1".utf8)
    /// The magic with its padding, the length of the footer and the magic again.
    private static let minimumBytes = 8 + 4 + 6
    private static let metadataV5: Int16 = 4
    private static let recordBatch: UInt8 = 3

    private let file: ByteRegion
    /// The end of the file: footer, length of the footer, magic.
    private let footer: FlatTable

    init(_ data: Data) throws(ArrowError) {
        guard data.count <= ArrowTable.maximumBytes else {
            throw .unsupported("\(data.count) bytes, the limit is \(ArrowTable.maximumBytes)")
        }
        let bytes = [UInt8](data)
        guard bytes.count >= Self.minimumBytes, bytes.starts(with: Self.magic),
            bytes.suffix(6).elementsEqual(Self.magic)
        else {
            throw .damaged("not an Arrow file")
        }
        file = ByteRegion(bytes)
        let end = file.count - 6 - 4
        let length = try Int(file.integer(Int32.self, at: end))
        footer = try FlatTable(root: file.part(at: end - length, count: length))
        let version = try footer.integer(Int16.self, 0)
        guard version == Self.metadataV5 else {
            throw .unsupported("metadata version V\(Int(version) + 1) instead of V5")
        }
    }

    func batch() throws(ArrowError) -> (rowCount: Int, columns: [(name: String, column: ArrowColumn)]) {
        let fields = try fields()
        let blocks = try footer.vector(3, size: 24)
        guard blocks.count == 1 else { throw .unsupported("\(blocks.count) record batches instead of one") }
        let block = try blocks.element(0)
        let metadata = try file.part(
            at: Int(block.integer(Int64.self, at: 0)), count: Int(block.integer(Int32.self, at: 8)))
        // The first part was found to be inside the file, so this sum is small.
        let body = try file.part(
            at: Int(block.integer(Int64.self, at: 0)) + metadata.count, count: Int(block.integer(Int64.self, at: 16)))

        guard try metadata.integer(Int32.self, at: 0) == -1 else {
            throw .unsupported("a message in the format before Arrow 0.15")
        }
        let length = try Int(metadata.integer(Int32.self, at: 4))
        let message = try FlatTable(root: metadata.part(at: 8, count: length))
        guard try message.integer(UInt8.self, 1) == Self.recordBatch, let batch = try message.table(2) else {
            throw .damaged("another message instead of the record batch")
        }
        guard try batch.table(3) == nil else { throw .unsupported("compression") }
        let rows = try batch.integer(Int64.self, 0)
        guard rows <= Self.maximumRows else { throw .unsupported("\(rows) rows, the limit is \(Self.maximumRows)") }
        guard rows >= 0 else { throw .damaged("\(rows) rows") }

        var reader = try ColumnReader(rowCount: Int(rows), batch: batch, body: body)
        guard reader.nodeCount == fields.count else { throw .damaged("the batch does not match the schema") }
        var columns: [(name: String, column: ArrowColumn)] = []
        for field in fields { columns.append((field.name, try reader.next(field))) }
        guard reader.isAtEnd else { throw .damaged("the batch does not match the schema") }
        return (reader.rowCount, columns)
    }

    private func fields() throws(ArrowError) -> [ArrowField] {
        guard let schema = try footer.table(1) else { throw .damaged("no schema") }
        guard try schema.integer(Int16.self, 0) == 0 else { throw .unsupported("big endian values") }
        let vector = try schema.vector(1, size: 4)
        guard vector.count <= Self.maximumColumns else {
            throw .unsupported("\(vector.count) columns, the limit is \(Self.maximumColumns)")
        }
        var fields: [ArrowField] = []
        var names: Set<String> = []
        for index in 0..<vector.count {
            let field = try vector.table(index)
            let name = try field.vector(0, size: 1)
            guard name.count <= Self.maximumNameBytes else {
                throw .unsupported("a column name of \(name.count) bytes")
            }
            fields.append(try ArrowField(name: name.text(), field))
            guard names.insert(name.text()).inserted else {
                throw .unsupported("two columns are named \"\(name.text())\"")
            }
        }
        return fields
    }
}

struct ArrowField {
    enum Kind { case boolean, integer, number, text }

    /// The names of the union Type, by number.
    private static let typeNames = [
        "none", "Null", "Int", "FloatingPoint", "Binary", "Utf8", "Bool", "Decimal", "Date", "Time", "Timestamp",
        "Interval", "List", "Struct", "Union", "FixedSizeBinary", "FixedSizeList", "Map", "Duration", "LargeBinary",
        "LargeUtf8", "LargeList", "RunEndEncoded", "BinaryView", "Utf8View", "ListView", "LargeListView",
    ]

    let name: String
    let kind: Kind

    init(name: String, _ field: FlatTable) throws(ArrowError) {
        self.name = name
        guard try field.table(4) == nil else { throw .unsupported("column \"\(name)\" uses a dictionary") }
        guard let type = try field.table(3) else { throw .damaged("column \"\(name)\" has no type") }
        let number = try Int(field.integer(UInt8.self, 2))
        let typeName: String
        switch Self.typeNames.indices.contains(number) ? Self.typeNames[number] : "type \(number)" {
        case "Int":
            typeName = try (type.integer(UInt8.self, 1) == 0 ? "UInt" : "Int") + "\(type.integer(Int32.self, 0))"
        case "FloatingPoint":
            let precision = try type.integer(Int16.self, 0)
            typeName = [0: "Float16", 1: "Float32", 2: "Float64"][precision] ?? "FloatingPoint"
        case let other: typeName = other
        }
        switch typeName {
        case "Bool": kind = .boolean
        case "Int64": kind = .integer
        case "Float64": kind = .number
        case "Utf8": kind = .text
        default: throw .unsupported("column \"\(name)\" has the type \(typeName)")
        }
    }
}

/// Reads the columns of a record batch in order. Each has a node with its length and its
/// number of nulls, then two or three buffers in the body.
private struct ColumnReader {
    let rowCount: Int
    private let body: ByteRegion
    private let nodes: FlatVector
    private let buffers: FlatVector
    private var nextNode = 0
    private var nextBuffer = 0

    var nodeCount: Int { nodes.count }
    var isAtEnd: Bool { nextBuffer == buffers.count }

    init(rowCount: Int, batch: FlatTable, body: ByteRegion) throws(ArrowError) {
        self.rowCount = rowCount
        self.body = body
        nodes = try batch.vector(1, size: 16)
        buffers = try batch.vector(2, size: 16)
    }

    mutating func next(_ field: ArrowField) throws(ArrowError) -> ArrowColumn {
        let node = try nodes.element(nextNode)
        nextNode += 1
        guard try node.integer(Int64.self, at: 0) == rowCount else {
            throw .damaged("column \"\(field.name)\" has another number of rows")
        }
        let nullCount = try node.integer(Int64.self, at: 8)
        let bitmap = try buffer()
        // A writer may leave the bitmap out when no value is null.
        guard bitmap.count > 0 || nullCount == 0 else {
            throw .damaged("column \"\(field.name)\" does not say which values are null")
        }
        let validity = try bitmap.count == 0 ? nil : bitmap.bits(count: rowCount)

        switch field.kind {
        case .boolean:
            return .boolean(ArrowValues(elements: try buffer().bits(count: rowCount), validity: validity))
        case .integer:
            return .integer(
                ArrowValues(elements: try buffer().integers(Int64.self, count: rowCount), validity: validity))
        case .number:
            let bits = try buffer().integers(UInt64.self, count: rowCount)
            return .number(ArrowValues(elements: bits.map(Double.init(bitPattern:)), validity: validity))
        case .text:
            // A column without rows may have no offsets at all.
            let offsets = try buffer().integers(Int32.self, count: rowCount == 0 ? 0 : rowCount + 1)
            let text = try buffer()
            var previous: Int32 = 0
            for offset in offsets {
                guard offset >= previous, offset <= text.count else {
                    throw .damaged("a text offset of column \"\(field.name)\"")
                }
                previous = offset
            }
            return .text(ArrowText(offsets: offsets, text: text, validity: validity))
        }
    }

    /// The next buffer. It may be longer than needed.
    private mutating func buffer() throws(ArrowError) -> ByteRegion {
        guard nextBuffer < buffers.count else { throw .damaged("the batch does not match the schema") }
        let entry = try buffers.element(nextBuffer)
        nextBuffer += 1
        return try body.part(at: Int(entry.integer(Int64.self, at: 0)), count: Int(entry.integer(Int64.self, at: 8)))
    }
}
