import Foundation
import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// What the shared scenarios do not reach.
@MainActor @Suite struct CameraStillsTests {
    /// Answers for the still of each camera, and counts the requests.
    @MainActor private final class Server: HTTPTransport {
        var answers: [String: HTTPResponse] = [:]
        private(set) var asked: [String] = []

        nonisolated init() {}

        func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
            let camera = request.url.pathComponents[3]
            asked.append(camera)
            return answers[camera] ?? .json(503, "")
        }
    }

    private let server = Server()
    private let clock = ManualClock()
    private let stills: CameraStills
    private let time = Date(serverText: "2026-06-12T11:59:30Z")!

    init() throws {
        stills = CameraStills(
            api: CamerasAPI(client: try signedInClient(server), address: host01), time: clock.screenTime)
        stills.isAllowed = true
    }

    private func picture(_ text: String, at time: String? = "2026-06-12T11:59:30Z") -> HTTPResponse {
        .json(200, text, headers: time.map { ["X-Camera-Captured-At": $0] } ?? [:])
    }

    private func still(of camera: String, isNot old: CameraStill? = nil) async throws -> CameraStill? {
        for _ in 0..<50_000 where stills.still(of: camera) == old { try await Task.sleep(for: .microseconds(100)) }
        return stills.still(of: camera)
    }

    /// The screen looks for the still each second. Returns when that sends a request.
    private func untilAsked(for camera: String) async throws {
        let before = server.asked.count
        for _ in 0..<50_000 where server.asked.count == before {
            stills.want([camera], on: server)
            try await Task.sleep(for: .microseconds(100))
        }
        try #require(server.asked.count == before + 1)
    }

    private func isNotAsked(for camera: String) async throws -> Bool {
        let before = server.asked.count { $0 == camera }
        // A new camera is asked for after this one, so its answer shows that no request for this one is on its way.
        let other = "other-\(server.asked.count)"
        stills.want([camera, other], on: server)
        #expect(try await still(of: other) != nil)
        return server.asked.count { $0 == camera } == before
    }

    @Test func anOldPictureStaysWithItsTimeWhenThereIsNoNewerOne() async throws {
        server.answers["camera-1"] = picture("first")
        stills.want(["camera-1"], on: server)
        #expect(try await still(of: "camera-1") == .picture(Data("first".utf8), capturedAt: time))
        clock.move(to: .seconds(59))
        #expect(try await isNotAsked(for: "camera-1"))
        server.answers["camera-1"] = .json(404, #"{"reason":"agent_offline"}"#, headers: ["Retry-After": "30"])
        clock.move(to: .seconds(60))
        try await untilAsked(for: "camera-1")
        #expect(try await isNotAsked(for: "camera-1"))
        #expect(stills.still(of: "camera-1") == .picture(Data("first".utf8), capturedAt: time))
        clock.move(to: .seconds(89))
        #expect(try await isNotAsked(for: "camera-1"))
        clock.move(to: .seconds(90))
        try await untilAsked(for: "camera-1")
    }

    @Test(arguments: [nil, "yesterday"])
    func aPictureWithoutATimeIsNotShown(capturedAt: String?) async throws {
        server.answers["camera-1"] = picture("undated", at: capturedAt)
        stills.want(["camera-1"], on: server)
        #expect(try await still(of: "camera-1") == .missing("No picture. The camera did not give one."))
    }

    /// Whatever else the server says with it. Without a pause of its own the usual one counts, and it is never short.
    @Test(arguments: [(429, [:], 60), (503, ["Retry-After": "1"], 5)])
    func aBusyServerSaysNothingAboutTheCamera(status: Int, headers: [String: String], pause: Int) async throws {
        server.answers["camera-1"] = .json(status, #"{"reason":"camera_missing"}"#, headers: headers)
        stills.want(["camera-1"], on: server)
        #expect(try await still(of: "camera-1") == .missing("No picture. The server is busy."))
        clock.move(to: .seconds(pause - 1))
        #expect(try await isNotAsked(for: "camera-1"))
        clock.move(to: .seconds(pause))
        try await untilAsked(for: "camera-1")
    }

    @Test func aScreenThatLeavesLateDoesNotStopTheOther() async throws {
        for camera in 1...6 { server.answers["camera-\(camera)"] = picture("\(camera)") }
        let old = Server()
        stills.want(["camera-1"], on: old)
        // More than are loaded at once, so the last ones follow when the first ones are here.
        stills.want((2...6).map { "camera-\($0)" }, on: server)
        stills.leave(old)
        _ = try await still(of: "camera-6")
        #expect(server.asked.count == 6)
    }

    @Test func keepsOnlySoManyPictures() async throws {
        let cameras = (0..<120).map { "camera-\($0)" }
        for camera in cameras { server.answers[camera] = picture(camera) }
        stills.want(cameras, on: server)
        // All are in sight, so all stay.
        for camera in cameras { _ = try await still(of: camera) }
        #expect(cameras.allSatisfy { stills.still(of: $0) != nil })
        server.answers["one-more"] = picture("one-more")
        stills.want(["one-more"], on: server)
        _ = try await still(of: "one-more")
        #expect(cameras.allSatisfy { stills.still(of: $0) == nil })
    }
}
