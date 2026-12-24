/// A FlatBuffers table, the encoding of Arrow's metadata.
///
/// A table starts with the distance back to its vtable, which lists for each field where it
/// is in the table. A field that is not listed has its default value.
struct FlatTable {
    private let buffer: ByteRegion
    private let position: Int
    private let vtable: ByteRegion

    init(root buffer: ByteRegion) throws(ArrowError) {
        try self.init(buffer, at: Int(buffer.integer(UInt32.self, at: 0)))
    }

    fileprivate init(_ buffer: ByteRegion, at position: Int) throws(ArrowError) {
        let start = try position - Int(buffer.integer(Int32.self, at: position))
        let size = try buffer.integer(UInt16.self, at: start)
        self.buffer = buffer
        self.position = position
        vtable = try buffer.part(at: start, count: Int(size))
    }

    /// All defaults in the Arrow metadata that this app reads are zero.
    func integer<T: FixedWidthInteger>(_ type: T.Type, _ field: Int) throws(ArrowError) -> T {
        guard let start = try start(of: field) else { return 0 }
        return try buffer.integer(type, at: start)
    }

    func table(_ field: Int) throws(ArrowError) -> FlatTable? {
        guard let start = try start(of: field) else { return nil }
        return try FlatTable(buffer, at: buffer.target(of: start))
    }

    /// The elements of a vector, each of `size` bytes, or the bytes of a string.
    func vector(_ field: Int, size: Int) throws(ArrowError) -> FlatVector {
        guard let start = try start(of: field) else {
            return FlatVector(buffer: buffer, start: 0, count: 0, size: size)
        }
        let target = try buffer.target(of: start)
        let count = try Int(buffer.integer(UInt32.self, at: target))
        _ = try buffer.part(at: target + 4, count: count * size)
        return FlatVector(buffer: buffer, start: target + 4, count: count, size: size)
    }

    private func start(of field: Int) throws(ArrowError) -> Int? {
        let entry = 4 + field * 2
        guard entry + 2 <= vtable.count else { return nil }
        let offset = try vtable.integer(UInt16.self, at: entry)
        return offset == 0 ? nil : position + Int(offset)
    }
}

struct FlatVector {
    fileprivate let buffer: ByteRegion
    fileprivate let start: Int
    let count: Int
    fileprivate let size: Int

    func element(_ index: Int) throws(ArrowError) -> ByteRegion {
        try buffer.part(at: start + index * size, count: size)
    }

    /// The table that an element of a vector of tables refers to.
    func table(_ index: Int) throws(ArrowError) -> FlatTable {
        try FlatTable(buffer, at: buffer.target(of: start + index * size))
    }

    /// The elements of a vector of bytes as text.
    func text() -> String { buffer.text(start..<start + count) }
}

extension ByteRegion {
    /// References are unsigned distances from where they are stored.
    fileprivate func target(of reference: Int) throws(ArrowError) -> Int {
        try reference + Int(integer(UInt32.self, at: reference))
    }
}
