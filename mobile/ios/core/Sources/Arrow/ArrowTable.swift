import Foundation

/// Why the bytes are not an Arrow file this app reads. The text is for logs, not for users.
public enum ArrowError: Error, Equatable {
    /// A part of the format that ServiceRadar does not send, or more than it sends.
    case unsupported(String)
    case damaged(String)
}

/// The rows of a map layer.
public struct ArrowTable: Sendable {
    public static let maximumBytes = 32 * 1024 * 1024

    public let rowCount: Int
    /// In file order.
    public let columnNames: [String]
    private let columns: [String: ArrowColumn]

    /// Checks the whole file, so reading values afterwards cannot fail.
    public init(file: Data) throws(ArrowError) {
        let batch = try ArrowFile(file).batch()
        rowCount = batch.rowCount
        columnNames = batch.columns.map(\.name)
        columns = Dictionary(uniqueKeysWithValues: batch.columns.map { ($0.name, $0.column) })
    }

    public subscript(name: String) -> ArrowColumn? { columns[name] }
}

public enum ArrowColumn: Sendable {
    case boolean(ArrowValues<Bool>)
    case integer(ArrowValues<Int64>)
    case number(ArrowValues<Double>)
    case text(ArrowText)
}

/// One value for each row, nil for null. Rows outside the table are a programming error, as in an array.
public struct ArrowValues<Element: Sendable>: Sendable {
    // Inlinable, so that a loop in another module reads plain arrays.
    @usableFromInline let elements: [Element]
    @usableFromInline let validity: [Bool]?

    @inlinable public subscript(row: Int) -> Element? { isNull(row) ? nil : elements[row] }

    @inlinable public func isNull(_ row: Int) -> Bool {
        precondition(elements.indices.contains(row), "row outside the table")
        return if let validity { !validity[row] } else { false }
    }
}

/// One text for each row, made when asked for.
public struct ArrowText: Sendable {
    /// One more than there are rows, each checked against `text` and the one before it.
    let offsets: [Int32]
    let text: ByteRegion
    let validity: [Bool]?

    public subscript(row: Int) -> String? {
        isNull(row) ? nil : text.text(Int(offsets[row])..<Int(offsets[row + 1]))
    }

    public func isNull(_ row: Int) -> Bool {
        precondition(row >= 0 && row + 1 < offsets.count, "row outside the table")
        return if let validity { !validity[row] } else { false }
    }
}
