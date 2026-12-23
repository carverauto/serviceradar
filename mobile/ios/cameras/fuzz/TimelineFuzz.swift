import Foundation
import ServiceRadarCore

@testable import ServiceRadarCameras

private let day = RecordingDay(containing: Date(timeIntervalSince1970: 1_781_265_600), zone: .gmt).time
private let address = try! InstallationAddress("host01.example.com")

/// Whatever times a timeline has, its parts are in order within the day, and each one plays from its start. A ticket
/// stays on the installation.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzTimeline(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    let input = Data(UnsafeBufferPointer(start: data, count: size))
    if let recorded = try? RecordedTime(document: input).within(day) {
        var last = day.lowerBound
        for part in recorded.parts {
            precondition(part.lowerBound >= last && part.lowerBound < part.upperBound)
            precondition(part.upperBound <= day.upperBound)
            last = part.upperBound
            check(recorded, part)
        }
    }
    if let playback = try? Playback(document: input, at: address) {
        precondition(playback.playlist.scheme == "https" && playback.playlist.host() == "host01.example.com")
    }
    return 0
}

private func check(_ recorded: RecordedTime, _ part: Range<Date>) {
    guard let window = recorded.window(from: part.lowerBound) else { preconditionFailure() }
    precondition(window.time.lowerBound == part.lowerBound && window.time.upperBound <= part.upperBound)
    precondition(window.time.upperBound.timeIntervalSince(window.time.lowerBound) <= RecordedTime.longestWindow + 0.001)
    precondition(recorded.block(at: part.lowerBound) != nil)
    precondition(recorded.start(after: part.lowerBound).map { $0 >= part.upperBound } ?? true)
}
