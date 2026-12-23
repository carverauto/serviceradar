import Foundation
import ServiceRadarCore

@testable import ServiceRadarCameras

/// What a camera recorded on one day: 09:00 to 09:20, on with a smaller picture until 09:25, and 10:00 to 10:05.
@MainActor final class FakeRecordingServer: HTTPTransport {
    nonisolated static let day = Date(serverText: "2026-06-12T00:00:00Z")!

    /// The times of the windows that the app asked for, such as "09:00-09:10 main". The number of each is the
    /// ticket in its playlist.
    private(set) var windows: [String] = []
    private(set) var thumbnails: [String] = []
    private(set) var unanswered = 0
    var refusesPlayback = false
    /// In place of each small picture.
    var thumbnail: HTTPResponse?

    /// Keeps the next answers until `letGo`.
    var isHolding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    nonisolated init() {}

    /// "09:00" or "09:00:30" of the day.
    nonisolated static func at(_ time: String) -> Date {
        let parts = time.split(separator: ":").compactMap { Double($0) } + [0]
        return day + parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    nonisolated static func time(_ date: Date) -> String {
        let minutes = Int(date.timeIntervalSince(day)) / 60
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    func letGo() {
        isHolding = false
        for answer in held { answer.resume() }
        held = []
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        unanswered += 1
        defer { unanswered -= 1 }
        let response = answer(request)
        if isHolding { await withCheckedContinuation { held.append($0) } }
        return response
    }

    private func answer(_ request: HTTPRequest) -> HTTPResponse {
        let path = request.url.path
        if path.hasSuffix("/timeline") { return .json(200, Self.timeline) }
        if path.contains("/thumbnails/") {
            let block = request.url.lastPathComponent
            thumbnails.append(block)
            if let thumbnail { return thumbnail }
            return HTTPResponse(status: 200, headers: [:], body: Data(block.utf8))
        }
        guard let body = request.body, let window = try? JSONDecoder().decode(Window.self, from: body) else {
            return .json(422, "{}")
        }
        let (from, to) = (Self.time(Date(micros: window.fromUs)), Self.time(Date(micros: window.toUs)))
        windows.append("\(from)-\(to) \(window.profile)")
        if refusesPlayback { return .json(503, "{}") }
        let playlist = "/api/mobile/v1/media/cameras/camera-1/playlist.m3u8?media_token=\(windows.count)"
        return .json(201, #"{"data":{"playlist_path":"\#(playlist)","from_us":\#(window.fromUs)}}"#)
    }

    private struct Window: Decodable {
        let fromUs: Int64
        let toUs: Int64
        let profile: String

        private enum CodingKeys: String, CodingKey {
            case fromUs = "from_us"
            case toUs = "to_us"
            case profile = "stream_profile_id"
        }
    }

    private static var timeline: String {
        let blocks = [
            ("block-1", "09:00", "09:20", "main"), ("block-2", "09:20", "09:25", "small"),
            ("block-3", "10:00", "10:05", "main"),
        ].map { id, from, to, profile in
            #"{"id":"\#(id)","timeline_start_us":\#(at(from).micros),"timeline_end_us":\#(at(to).micros),"#
                + #""stream_profile_id":"\#(profile)","playable?":true}"#
        }
        return #"{"data":{"blocks":[\#(blocks.joined(separator: ","))]}}"#
    }
}
