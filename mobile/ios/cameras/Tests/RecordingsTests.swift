import Foundation
import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// What the shared scenarios do not reach.
@MainActor @Suite struct RecordingsTests {
    private let server = FakeRecordingServer()
    private let media = FakeMedia()
    private let clock = ManualClock()
    private let recordings: Recordings

    init() throws {
        let day = RecordingDay(containing: FakeRecordingServer.day, zone: .gmt)
        recordings = Recordings(
            "camera-1", on: day, api: CamerasAPI(client: try signedInClient(server), address: host01),
            media: media.media, time: clock.screenTime, now: { FakeRecordingServer.day + 86_400 * 7 })
    }

    private func at(_ time: String) -> Date { FakeRecordingServer.at(time) }

    private func player() throws -> FakePlayer { try #require(media.players.last) }

    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<50_000 where !condition() { try await Task.sleep(for: .microseconds(100)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    /// Shows the day and goes to a time.
    private func open(_ time: String) async throws {
        recordings.show()
        try await until { recordings.timeline.value != nil }
        recordings.jump(to: at(time))
        try await until { !recordings.isLoading }
    }

    @Test func aTimeInTheWindowNeedsNoRequest() async throws {
        try await open("09:00")
        recordings.jump(to: at("09:07"))
        #expect(recordings.position == at("09:07"))
        #expect(try player().position == 420)
        #expect(!recordings.isLoading && server.windows == ["09:00-09:10 main"])
    }

    @Test func aNextWindowThatComesLateIsPlayedAtTheEnd() async throws {
        try await open("09:00")
        recordings.play()
        server.isHolding = true
        let player = try player()
        player.position = 545
        recordings.follow()
        try await until { server.windows.count == 2 }
        player.happen(.ended)
        // The answer to the first question no longer counts.
        try await until { server.windows.count == 3 }
        #expect(recordings.state == .playing && recordings.isLoading)
        server.letGo()
        try await until { !recordings.isLoading }
        #expect(player.opened == ["media_token=1", "media_token=3"] && player.prepared == [])
        #expect(recordings.position == at("09:10") && recordings.state == .playing)
        #expect(server.windows.dropFirst() == ["09:10-09:20 main", "09:10-09:20 main"])
    }

    @Test func aNextWindowThatFailsIsAskedForAgainAtTheEnd() async throws {
        try await open("09:00")
        recordings.play()
        server.refusesPlayback = true
        let player = try player()
        for seconds in 540..<560 {
            player.position = Double(seconds)
            recordings.follow()
            try await until { server.windows.count == 2 && server.unanswered == 0 }
        }
        #expect(recordings.state == .playing)
        player.happen(.ended)
        try await until { recordings.state == .failed }
        #expect(recordings.position == at("09:10") && !recordings.isLoading)
        server.refusesPlayback = false
        recordings.retry()
        try await until { !recordings.isLoading }
        #expect(recordings.state == .playing && player.opened.last == "media_token=4")
    }

    @Test func theLastPartOfTheDayEndsWithoutANextTime() async throws {
        try await open("10:04")
        recordings.play()
        try player().happen(.ended)
        #expect(recordings.state == .gap && recordings.position == at("10:05") && recordings.nextStart == nil)
        recordings.play()
        #expect(recordings.state == .gap && server.windows.count == 1)
    }

    @Test func onlyTheLastJumpCounts() async throws {
        try await open("09:00")
        server.isHolding = true
        recordings.jump(to: at("09:12"))
        recordings.jump(to: at("10:02"))
        try await until { server.unanswered == 2 }
        // The player still has the first window.
        try player().happen(.playing)
        #expect(recordings.position == at("10:02") && recordings.state == .paused && recordings.isLoading)
        server.letGo()
        try await until { !recordings.isLoading }
        #expect(server.windows.suffix(2).sorted() == ["09:12-09:20 main", "10:02-10:05 main"])
        #expect(try player().opened.count == 2 && recordings.position == at("10:02"))
    }

    @Test func ticketsThatAreAlwaysRefusedEndTheTries() async throws {
        try await open("09:00")
        let player = try player()
        player.position = 65
        // It plays with the new ticket for a while, so the next refusal is another one.
        for opened in 2...3 {
            player.happen(.failed(.refused))
            #expect(recordings.isLoading)
            try await until { player.opened.count == opened && !recordings.isLoading }
        }
        player.hasVideo = false
        player.happen(.failed(.refused))
        try await until { player.opened.count == 4 }
        player.happen(.failed(.refused))
        #expect(recordings.state == .failed && server.windows.count == 4)
    }

    @Test func aUserWhoComesBackGoesOnAtTheSameTime() async throws {
        try await open("09:00")
        recordings.play()
        try player().position = 65
        recordings.close()
        #expect(try player().isClosed)
        #expect(recordings.position == at("09:01:05") && recordings.state == .paused && recordings.player == nil)
        recordings.show()
        recordings.play()
        try await until { !recordings.isLoading }
        #expect(media.players.count == 2 && recordings.state == .playing)
        #expect(server.windows.last == "09:01-09:11 main")
    }

    @Test func anotherDayStartsWithoutAPosition() async throws {
        try await open("09:00")
        recordings.play()
        recordings.open(recordings.day.next)
        #expect(try !player().isPlaying)
        #expect(recordings.position == nil && recordings.state == .paused)
        try await until { recordings.timeline.value == nil && recordings.timeline.state != .loading }
        // Nothing was recorded on it.
        recordings.play()
        #expect(recordings.position == nil && server.windows.count == 1)
    }

    @Test func aFastFingerLoadsOnlyWhatItStopsAt() async throws {
        try await open("09:00")
        let (thumbnails, recorded) = (recordings.thumbnails, try #require(recordings.timeline.value))
        server.isHolding = true
        for time in ["09:01", "09:21", "10:01"] { thumbnails.show(at(time), in: recorded) }
        try await until { server.thumbnails == ["block-1"] }
        server.letGo()
        try await until { thumbnails.picture == Data("block-3".utf8) }
        #expect(server.thumbnails == ["block-1", "block-3"])
        // This one is here already.
        thumbnails.show(at("09:01"), in: recorded)
        #expect(thumbnails.picture == Data("block-1".utf8))
        thumbnails.show(at("09:30"), in: recorded)
        #expect(thumbnails.picture == nil)
    }

    @Test func thePicturesBesideTheDayComeOneByOneAndOnlyForWhatIsInSight() async throws {
        try await open("09:00")
        let (pictures, recorded) = (recordings.pictures, try #require(recordings.timeline.value))
        server.isHolding = true
        for time in ["09:01", "09:21", "10:01"] { pictures.see(at(time), in: recorded) }
        pictures.leave(at("09:21"), in: recorded)
        try await until { server.thumbnails == ["block-1"] }
        server.letGo()
        try await until { pictures.picture(at: at("10:01"), in: recorded) == Data("block-3".utf8) }
        #expect(server.thumbnails == ["block-1", "block-3"])
        #expect(pictures.picture(at: at("09:01"), in: recorded) == Data("block-1".utf8))
    }

    /// Also when it asks for none, or does not say how long.
    @Test(arguments: [("0", 1), (nil, 5)] as [(String?, Int)])
    func aBusyServerIsAskedAgainOnlyAfterAPause(retryAfter: String?, seconds: Int) async throws {
        try await open("09:00")
        let (thumbnails, recorded) = (recordings.thumbnails, try #require(recordings.timeline.value))
        server.thumbnail = .json(429, "{}", headers: retryAfter.map { ["Retry-After": $0] } ?? [:])
        thumbnails.show(at("09:01"), in: recorded)
        try await until { thumbnails.message == "The server is busy." }
        server.thumbnail = nil
        clock.move(to: .milliseconds(seconds * 1000 - 1))
        recordings.follow()
        for _ in 0..<1000 { await Task.yield() }
        #expect(server.thumbnails.count == 1)
        clock.move(to: .seconds(seconds))
        recordings.follow()
        try await until { thumbnails.picture == Data("block-1".utf8) }
        #expect(thumbnails.message == nil && server.thumbnails.count == 2)
    }
}
