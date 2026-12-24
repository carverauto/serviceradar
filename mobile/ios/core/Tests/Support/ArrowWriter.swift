import Foundation

/// Writes Arrow files from the format description, with every number that a reader has to check open to change.
struct ArrowWriter: Sendable {
    struct Column: Sendable {
        var name: String
        /// The number of the type in the union Type, and its table.
        var type: (number: UInt8, fields: [FlatValue?])
        var rows: Int
        var nulls: Int64
        /// The validity bitmap first.
        var buffers: [[UInt8]]
        var dictionary: FlatValue?

        init(_ name: String, type: (UInt8, [FlatValue?]), valid: [Bool], values: [[UInt8]]) {
            self.name = name
            self.type = type
            rows = valid.count
            nulls = Int64(valid.count { !$0 })
            buffers = [nulls == 0 ? [] : bitmap(valid)] + values
        }

        init(_ name: String, booleans: [Bool?]) {
            self.init(
                name, type: (6, []), valid: booleans.map { $0 != nil }, values: [bitmap(booleans.map { $0 ?? false })])
        }

        init(_ name: String, integers: [Int64?]) {
            self.init(
                name, type: (2, [.number(Int32(64)), .number([1])]), valid: integers.map { $0 != nil },
                values: [integers.flatMap { littleEndian($0 ?? 0) }])
        }

        init(_ name: String, numbers: [Double?]) {
            self.init(
                name, type: (3, [.number(Int16(2))]), valid: numbers.map { $0 != nil },
                values: [numbers.flatMap { littleEndian(($0 ?? 0).bitPattern) }])
        }

        init(_ name: String, texts: [String?]) {
            var offsets = [Int32(0)]
            for text in texts { offsets.append(offsets.last! + Int32(text?.utf8.count ?? 0)) }
            self.init(
                name, type: (5, []), valid: texts.map { $0 != nil },
                values: [offsets.flatMap(littleEndian), texts.flatMap { Array(($0 ?? "").utf8) }])
        }
    }

    var columns: [Column]
    var rows: Int64
    var version = Int16(4)
    var bigEndian = false
    var batches = 1
    var compression: FlatValue?
    /// The number of the batch's message in the union MessageHeader.
    var messageKind = UInt8(3)
    /// Replaces where a buffer of the batch is said to be.
    var place: (buffer: Int, offset: Int64, length: Int64)?
    /// Replaces where the record batch is said to be.
    var block: (offset: Int64, metadata: Int32, body: Int64)?

    init(_ columns: Column...) { self.init(columns) }

    init(_ columns: [Column]) {
        self.columns = columns
        rows = Int64(columns.first?.rows ?? 0)
    }

    func file() -> Data {
        var bytes = Array("ARROW1".utf8) + [0, 0]
        bytes += message(kind: 1, header: schema, bodyLength: 0)

        var places: [[UInt8]] = []
        var body: [UInt8] = []
        for (index, buffer) in columns.flatMap(\.buffers).enumerated() {
            let (offset, length) =
                place?.buffer == index ? (place!.offset, place!.length) : (Int64(body.count), Int64(buffer.count))
            places.append(littleEndian(offset) + littleEndian(length))
            body += buffer
            body.pad(to: 8)
        }
        let nodes = columns.map { littleEndian(Int64($0.rows)) + littleEndian($0.nulls) }
        let batch = FlatValue.table([.number(rows), .structs(nodes), .structs(places), compression])
        let metadata = message(kind: messageKind, header: batch, bodyLength: body.count)
        let (offset, metadataLength, bodyLength) =
            block ?? (Int64(bytes.count), Int32(metadata.count), Int64(body.count))
        let blockBytes = littleEndian(offset) + littleEndian(metadataLength) + [0, 0, 0, 0] + littleEndian(bodyLength)
        bytes += metadata + body
        bytes += [0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]

        let blocks = Array(repeating: blockBytes, count: batches)
        let footer = FlatValue.table([.number(version), schema, nil, .structs(blocks)]).root()
        bytes += footer + littleEndian(Int32(footer.count)) + Array("ARROW1".utf8)
        return Data(bytes)
    }

    private var schema: FlatValue {
        let fields = columns.map { column in
            FlatValue.table([
                .string(column.name), .number([1]), .number([column.type.number]), .table(column.type.fields),
                column.dictionary, .tables([]),
            ])
        }
        return .table([bigEndian ? .number(Int16(1)) : nil, .tables(fields)])
    }

    private func message(kind: UInt8, header: FlatValue, bodyLength: Int) -> [UInt8] {
        var metadata = FlatValue.table([.number(version), .number([kind]), header, .number(Int64(bodyLength))]).root()
        metadata.pad(to: 8)
        return [0xFF, 0xFF, 0xFF, 0xFF] + littleEndian(Int32(metadata.count)) + metadata
    }
}

func bitmap(_ bits: [Bool]) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
    for (index, bit) in bits.enumerated() where bit { bytes[index / 8] |= 1 << (index % 8) }
    return bytes
}
