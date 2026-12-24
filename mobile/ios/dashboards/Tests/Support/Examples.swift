import Foundation
import ServiceRadarDashboards
import Testing

/// The documents in `Examples`, by file name without the extension.
let examples: [String: Data] = {
    let paths = ProcessInfo.processInfo.environment["EXAMPLES", default: ""].split(separator: " ").map(String.init)
    return Dictionary(
        uniqueKeysWithValues: paths.map { path in
            let file = URL(fileURLWithPath: path)
            return (file.deletingPathExtension().lastPathComponent, try! Data(contentsOf: file))
        })
}()

func example(_ name: String) throws -> Data {
    try #require(examples[name], "no example \(name)")
}

/// A time on the day all examples are from.
func time(_ hour: Int, _ minute: Int, _ second: Double = 0) -> Date {
    // 2027-01-02T00:00:00Z
    Date(timeIntervalSince1970: 1_798_848_000 + Double(hour * 3600 + minute * 60) + second)
}
