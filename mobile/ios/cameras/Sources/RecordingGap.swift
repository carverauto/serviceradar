import Foundation
import ServiceRadarExplore

/// Time of a day in which a camera was not recorded.
public struct RecordingGap: Equatable, Sendable {
    public let start: Date
    /// Now for one that goes on.
    public let end: Date
    public let isOpen: Bool
    /// "No video came from the camera". Nil when the server does not say why.
    public let reason: String?

    /// `code` is the server's word.
    init(start: Date, end: Date, isOpen: Bool, code: String?) {
        self.start = start
        self.end = end
        self.isOpen = isOpen
        reason =
            switch code {
            case "source_unavailable": "No video came from the camera"
            case "run_stopped": "The recording stopped"
            case "nvr_refused": "The recorder gave no video"
            case "archive_capacity_exhausted": "The storage was full"
            default: nil
            }
    }

    /// "2 h 10 min"
    public var length: String { lengthText(from: start, to: end) }
}
