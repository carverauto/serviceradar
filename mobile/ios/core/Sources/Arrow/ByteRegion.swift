/// A part of a file, little endian.
///
/// Offsets and lengths come from the file, so every read checks them. The check compares
/// without adding, so no value can overflow.
struct ByteRegion: Sendable {
    private let file: [UInt8]
    private let range: Range<Int>

    var count: Int { range.count }

    init(_ file: [UInt8]) {
        self.file = file
        range = 0..<file.count
    }

    private init(file: [UInt8], range: Range<Int>) {
        self.file = file
        self.range = range
    }

    func part(at offset: Int, count: Int) throws(ArrowError) -> ByteRegion {
        guard count >= 0, count <= range.count, offset >= 0, offset <= range.count - count else {
            throw .damaged("\(count) bytes at \(offset) are outside a part of \(range.count) bytes")
        }
        let start = range.lowerBound + offset
        return ByteRegion(file: file, range: start..<start + count)
    }

    func integer<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) throws(ArrowError) -> T {
        try part(at: offset, count: MemoryLayout<T>.size).integers(type, count: 1)[0]
    }

    /// The integers at the start of this part.
    func integers<T: FixedWidthInteger>(_ type: T.Type, count: Int) throws(ArrowError) -> [T] {
        let size = MemoryLayout<T>.size
        let values = try part(at: 0, count: count * size)
        return values.file[values.range].withUnsafeBytes { bytes in
            (0..<count).map { T(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * size, as: T.self)) }
        }
    }

    /// The bits at the start of this part, numbered from the lowest bit of each byte.
    func bits(count: Int) throws(ArrowError) -> [Bool] {
        let bytes = try integers(UInt8.self, count: (count + 7) / 8)
        return (0..<count).map { bytes[$0 / 8] >> ($0 % 8) & 1 == 1 }
    }

    /// Text that is not valid UTF-8 gets replacement characters. The range must be inside this part.
    func text(_ part: Range<Int>) -> String {
        String(decoding: file[range.lowerBound + part.lowerBound..<range.lowerBound + part.upperBound], as: UTF8.self)
    }
}
