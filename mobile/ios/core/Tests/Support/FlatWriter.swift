import Foundation

/// A FlatBuffers value, written from the format description. A nil field is left out of its table.
indirect enum FlatValue: Sendable {
    /// A number, stored in the table itself.
    case number([UInt8])
    case string(String)
    case structs([[UInt8]])
    case tables([FlatValue])
    case table([FlatValue?])

    static func number(_ value: some FixedWidthInteger) -> FlatValue { .number(littleEndian(value)) }

    /// A buffer with this table as its root.
    func root() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let start = append(to: &bytes)
        bytes.replaceSubrange(0..<4, with: littleEndian(UInt32(start)))
        return bytes
    }

    /// Returns where the value starts.
    private func append(to bytes: inout [UInt8]) -> Int {
        switch self {
        case .number: fatalError("a number has no place of its own")
        case .string(let text):
            bytes.pad(to: 4)
            let start = bytes.count
            bytes += littleEndian(UInt32(text.utf8.count)) + Array(text.utf8) + [0]
            return start
        case .structs(let elements):
            bytes.pad(to: 8)
            bytes += [0, 0, 0, 0]
            let start = bytes.count
            bytes += littleEndian(UInt32(elements.count)) + elements.joined()
            return start
        case .tables(let tables):
            bytes.pad(to: 4)
            let start = bytes.count
            bytes += littleEndian(UInt32(tables.count)) + [UInt8](repeating: 0, count: 4 * tables.count)
            for (index, table) in tables.enumerated() {
                let target = table.append(to: &bytes)
                bytes.refer(from: start + 4 + 4 * index, to: target)
            }
            return start
        case .table(let fields):
            // Each field takes eight bytes, so that every number is aligned.
            bytes.pad(to: 8)
            let vtable = bytes.count
            bytes += littleEndian(UInt16(4 + 2 * fields.count)) + littleEndian(UInt16(8 + 8 * fields.count))
            for (index, field) in fields.enumerated() {
                bytes += littleEndian(UInt16(field == nil ? 0 : 8 + 8 * index))
            }
            bytes.pad(to: 8)
            let start = bytes.count
            bytes += littleEndian(Int32(start - vtable)) + [UInt8](repeating: 0, count: 4 + 8 * fields.count)
            for (index, field) in fields.enumerated() {
                let place = start + 8 + 8 * index
                switch field {
                case nil: break
                case .number(let value)?: bytes.replaceSubrange(place..<place + value.count, with: value)
                case let value?:
                    let target = value.append(to: &bytes)
                    bytes.refer(from: place, to: target)
                }
            }
            return start
        }
    }
}

func littleEndian(_ value: some FixedWidthInteger) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }

extension [UInt8] {
    mutating func pad(to alignment: Int) {
        while !count.isMultiple(of: alignment) { append(0) }
    }

    fileprivate mutating func refer(from place: Int, to target: Int) {
        replaceSubrange(place..<place + 4, with: littleEndian(UInt32(target - place)))
    }
}
