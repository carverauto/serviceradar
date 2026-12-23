import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The recordings of one camera: a day with its recorded parts, and the player.
///
/// The server gives tickets for ten minutes of video at most. The app asks for the next one before the end, and
/// for a new one when a ticket ran out, and the user notices neither.
@MainActor @Observable
public final class Recordings {
    public enum State: Equatable, Sendable {
        case paused
        case playing
        /// Nothing was recorded at the position. `nextStart` is when it goes on.
        case gap
        /// The user can try again.
        case failed
    }

    public nonisolated static let failedText = "The recording could not be played."
    public nonisolated static let emptyText = "Nothing was recorded on this day."

    /// The part of the video that the player has.
    private struct Current {
        let window: RecordedTime.Window
        /// Where the playlist starts.
        let start: Date
    }

    /// The next part is asked for so long before the end.
    private static let preparingTime: TimeInterval = 60

    public private(set) var day: RecordingDay
    /// The recorded parts of the day.
    public let timeline: Part<RecordedTime>
    /// Where the user is. Nil before they chose a place.
    public private(set) var position: Date?
    public private(set) var state = State.paused
    /// It is about to play or to show a picture.
    public private(set) var isLoading = false
    /// What the view shows.
    public private(set) var player: (any RecordingPlayer)?
    /// Small pictures while the user looks for a place.
    public let thumbnails: RecordingThumbnails
    /// The pictures beside the timeline.
    public let pictures: DayPictures

    @ObservationIgnored private let camera: String
    @ObservationIgnored private let api: CamerasAPI
    @ObservationIgnored private let media: CameraMedia
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var isShown = false
    @ObservationIgnored private var wantsToPlay = false
    @ObservationIgnored private var current: Current?
    @ObservationIgnored private var next: Current?
    @ObservationIgnored private var asking: Task<Void, Never>?
    /// Kept when it fails, so that the app does not ask each second.
    @ObservationIgnored private var askingNext: Task<Void, Never>?
    /// The ticket is new, and nothing was seen of its video yet.
    @ObservationIgnored private var isRenewed = false

    public init(
        _ camera: String, on day: RecordingDay, api: CamerasAPI, media: CameraMedia, time: ScreenTime = .system,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.camera = camera
        self.day = day
        self.api = api
        self.media = media
        self.now = now
        timeline = Part(time: time, Self.load(camera, day, api))
        thumbnails = RecordingThumbnails(camera, api: api, time: time)
        pictures = DayPictures(camera, api: api, time: time)
    }

    private static func load(_ camera: String, _ day: RecordingDay, _ api: CamerasAPI) -> Part<RecordedTime>.Load {
        { () async throws(APIError) in
            let recorded = try await api.timeline(of: camera, day.time)
            return recorded.parts.isEmpty ? nil : recorded
        }
    }

    private var recorded: RecordedTime { timeline.value ?? .nothing }

    /// When nothing was recorded, in the order of the day.
    public var gaps: [RecordingGap] { recorded.gaps(of: day.time, now: now()) }

    /// The day for a drawing. Nil before its recordings are here.
    public var axis: DayAxis? { timeline.value.map { DayAxis(day, $0, gaps: gaps, now: now()) } }

    /// Today goes on. To be called again each second while the user sees the day, but not its recordings.
    public func refreshDay() {
        pictures.ask()
        if day.time.contains(now()) { timeline.refreshIfDue() }
    }

    /// When it goes on after a gap.
    public var nextStart: Date? {
        guard state == .gap, let position else { return nil }
        return recorded.start(after: position)
    }

    // MARK: The user

    /// The user sees the recordings.
    public func show() {
        isShown = true
        timeline.show()
    }

    /// The user leaves them. The position stays.
    public func close() {
        readPosition()
        isShown = false
        wantsToPlay = false
        drop()
        player?.close()
        player = nil
        if state == .playing { state = .paused }
    }

    public func open(_ day: RecordingDay) {
        guard day != self.day else { return }
        self.day = day
        drop()
        player?.pause()
        wantsToPlay = false
        position = nil
        state = .paused
        timeline.restart(Self.load(camera, day, api))
    }

    /// Goes to a time of the day.
    public func jump(to time: Date) {
        guard timeline.state != .loading else { return }
        let time = min(max(time, day.time.lowerBound), day.time.upperBound)
        position = time
        // A player that has failed plays nothing any more.
        guard state != .failed, let current, current.window.time.contains(time) else { return load() }
        player?.seek(to: time.timeIntervalSince(current.start))
    }

    /// Goes back for a number below zero.
    public func skip(seconds: Double) {
        if let position { jump(to: position + seconds) }
    }

    /// What a choice of hour and minute begins with.
    public var timeToChoose: Date {
        position ?? min(now(), day.time.upperBound - 60)
    }

    /// Goes to the next recorded part.
    public func stepForward() {
        if let start = recorded.start(after: position ?? .distantPast) { jump(to: start) }
    }

    public func stepBack() {
        if let start = position.flatMap(recorded.start(before:)) { jump(to: start) }
    }

    /// Without a position it starts with the first recorded part, and in a gap with the next one.
    public func play() {
        wantsToPlay = true
        if position == nil || state == .gap { return stepForward() }
        if state == .failed || (current == nil && asking == nil) { return load() }
        state = .playing
        if current != nil { player?.play() }
    }

    public func pause() {
        wantsToPlay = false
        if state == .playing { state = .paused }
        player?.pause()
    }

    /// Tries again what failed: to play, or to load the day.
    public func retry() {
        if state == .failed { load() } else if case .failed = timeline.state { timeline.retry() }
    }

    // MARK: Playing

    /// Reads where the player is, and asks for what it needs soon. To be called again each second.
    public func follow() {
        guard isShown else { return }
        thumbnails.ask()
        refreshDay()
        readPosition()
        guard let current, let position, askingNext == nil, state == .playing else { return }
        let end = current.window.time.upperBound
        if end.timeIntervalSince(position) <= Self.preparingTime { prepareNext(from: end, current.window.profile) }
    }

    private func readPosition() {
        if let current, let player { position = min(current.start + player.position, current.window.time.upperBound) }
    }

    /// Asks for a ticket and plays from the position.
    private func load() {
        guard let position else { return }
        let profile = current?.window.profile
        drop()
        isRenewed = false
        // What is on the screen is from somewhere else.
        player?.pause()
        guard let window = recorded.window(from: position, profile: profile) else {
            state = .gap
            return
        }
        state = wantsToPlay ? .playing : .paused
        isLoading = true
        let (api, camera) = (api, camera)
        asking = Task {
            let answer = await Self.ask(api, camera, window)
            guard !Task.isCancelled else { return }
            asking = nil
            switch answer {
            case .success(let playback): start(playback, window, at: position)
            case .failure: fail()
            }
        }
    }

    private func start(_ playback: Playback, _ window: RecordedTime.Window, at position: Date) {
        let player = player ?? media.play { [weak self] in self?.happened($0) }
        self.player = player
        current = Current(window: window, start: playback.start)
        player.open(playback.playlist, at: max(position.timeIntervalSince(playback.start), 0))
        if wantsToPlay { player.play() } else { player.pause() }
    }

    private func prepareNext(from end: Date, _ profile: String?) {
        guard let window = recorded.window(from: end, profile: profile) else { return }
        let (api, camera) = (api, camera)
        askingNext = Task {
            let answer = await Self.ask(api, camera, window)
            // Without it, the app asks again at the end.
            guard !Task.isCancelled, case .success(let playback) = answer else { return }
            next = Current(window: window, start: playback.start)
            player?.prepareNext(playback.playlist)
        }
    }

    private nonisolated static func ask(
        _ api: CamerasAPI, _ camera: String, _ window: RecordedTime.Window
    ) async -> Result<Playback, APIError> {
        do throws(APIError) { return .success(try await api.playback(of: camera, window)) } catch {
            return .failure(error)
        }
    }

    /// Nothing of the player's playlist counts any more.
    private func drop() {
        asking?.cancel()
        asking = nil
        current = nil
        isLoading = false
        dropNext()
    }

    private func dropNext() {
        askingNext?.cancel()
        askingNext = nil
        next = nil
    }

    private func happened(_ event: PlayerEvent) {
        // The player still speaks of a playlist that is no longer wanted.
        guard let current else { return }
        switch event {
        case .loading: isLoading = true
        case .playing, .paused:
            state = event == .playing ? .playing : .paused
            isLoading = false
            isRenewed = false
        case .nextStarted:
            self.current = next ?? current
            dropNext()
        case .ended:
            position = current.window.time.upperBound
            // Loads the next part, or shows the gap.
            load()
        case .failed(let failure):
            readPosition()
            // The ticket ran out. The user need not know.
            guard failure == .refused, !isRenewed else { return fail() }
            load()
            isRenewed = true
        }
    }

    private func fail() {
        drop()
        player?.pause()
        state = .failed
    }
}
