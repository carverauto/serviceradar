/// A name in the order in which a person counts: "Gi1/0/2" stands before "Gi1/0/10".
struct NaturalName: Comparable {
    /// Digits, or what stands between them.
    private struct Piece: Comparable {
        let isNumber: Bool
        var bytes: [UInt8] = []

        static func < (left: Self, right: Self) -> Bool {
            guard left.isNumber == right.isNumber else { return left.isNumber }
            if left.isNumber, left.bytes.count != right.bytes.count { return left.bytes.count < right.bytes.count }
            return left.bytes.lexicographicallyPrecedes(right.bytes)
        }
    }

    private var pieces: [Piece] = []

    init(_ name: String) {
        for byte in name.lowercased().utf8 {
            let isNumber = (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            if pieces.last?.isNumber != isNumber { pieces.append(Piece(isNumber: isNumber)) }
            let last = pieces.count - 1
            // A zero at the front of a number does not count.
            if isNumber, byte == UInt8(ascii: "0"), pieces[last].bytes.isEmpty { continue }
            pieces[last].bytes.append(byte)
        }
    }

    static func < (left: Self, right: Self) -> Bool { left.pieces.lexicographicallyPrecedes(right.pieces) }
}
