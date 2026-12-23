/// The ports of a device as they are numbered: odd ones above, even ones below.
public struct PortFace: Equatable, Sendable {
    public enum Mark: Equatable, Sendable {
        /// The part of its speed that a port uses, or nil when it is not known.
        case used(Double?)
        case errors(Double?)
        case down
        /// Nothing is connected, or it is switched off.
        case free
        case unknown
    }

    public struct Tile: Equatable, Sendable {
        public let mark: Mark
        public let column: Int
        /// 0 or 1 in its bank.
        public let row: Int
        /// Two rows that stand together.
        public let bank: Int
        /// Only at the ends of a bank.
        public let number: String?
    }

    public let tiles: [Tile]
    public let banks: Int
    public let columns: Int

    /// `ports` have their number and stand in its order. A bank has `columns` ports in each of its two rows.
    public init(_ ports: [(number: String, mark: Mark)], columns: Int) {
        let size = 2 * columns
        self.columns = columns
        banks = (ports.count + size - 1) / size
        tiles = ports.enumerated().map { index, port in
            let (place, isLast) = (index % size, index >= ports.count - 2)
            let isAtEnd = place < 2 || place >= size - 2 || isLast
            return Tile(
                mark: port.mark, column: place / 2, row: place % 2, bank: index / size,
                number: isAtEnd ? port.number : nil)
        }
    }
}
