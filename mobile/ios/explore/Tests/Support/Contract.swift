import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

@testable import ServiceRadarExplore

/// A file of `contracts/mobile`, which the server's own code made.
func contract(_ name: String) throws -> Data {
    let file = ProcessInfo.processInfo.environment["CONTRACTS_BUILD_FILE", default: ""]
    return try Data(contentsOf: URL(filePath: file).deletingLastPathComponent().appending(path: name + ".json"))
}

/// The time at which the contract files were made.
let context = RowContext(
    formats: Formats(timeZone: .gmt, locale: Locale(identifier: "en_US")),
    now: Date(serverText: "2026-06-12T12:00:00Z")!)

func at(_ time: String) -> String { context.formats.dateTime(time) }

/// A row of a list as the user reads it: title, second line, and the mark behind them.
func words(_ row: RowView) -> [String] {
    [row.title, row.detail, row.value, row.status.map { "\($0)" }].compactMap(\.self)
}

/// The answer to a query with these rows.
func answer(_ rows: [SRQLRow], next: String? = nil) throws -> SRQLResult {
    let rows = rows.map { JSONValue.object($0).json }.joined(separator: ",")
    let cursor = next.map { "\"\($0)\"" } ?? "null"
    return try SRQLResult(document: Data(#"{"results":[\#(rows)],"pagination":{"next_cursor":\#(cursor)}}"#.utf8))
}
