import Foundation
import ServiceRadarCore

/// Any bytes are refused or give a table within the limits, whose every value can be read.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzArrow(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    guard let table = try? ArrowTable(file: Data(UnsafeBufferPointer(start: data, count: size))) else { return 0 }
    precondition(table.rowCount <= 20_000 && table.columnNames.count <= 64)
    for name in table.columnNames {
        guard let column = table[name] else { preconditionFailure("a column is missing") }
        for row in 0..<table.rowCount {
            switch column {
            case .boolean(let values): precondition((values[row] == nil) == values.isNull(row))
            case .integer(let values): precondition((values[row] == nil) == values.isNull(row))
            case .number(let values): precondition((values[row] == nil) == values.isNull(row))
            case .text(let values): precondition((values[row]?.utf8.count ?? 0) <= 3 * size)
            }
        }
    }
    return 0
}
