import AVFoundation
import Combine

/// Plays recorded video from HLS playlists of the installation, one after the other, without sound.
///
/// `RecordingVideoView` shows the video. `onEvent` is not called after `close`.
@MainActor
public final class RecordingPlayer {
    let player = AVQueuePlayer()

    private let onEvent: @MainActor (RecordingEvent) -> Void
    private let check = PlaylistCheck()
    private var playlist: URL?
    private var item: AVPlayerItem?
    private var next: (playlist: URL, item: AVPlayerItem)?
    private var state: RecordingState?
    private var wantsToPlay = false
    /// Where the player is on its way to.
    private var target: TimeInterval?
    private var hasEnded = false
    private var hasFailed = false

    private var opening: Task<Void, Never>?
    private var preparing: Task<Void, Never>?
    private var checking: Task<Void, Never>?
    private var itemEvents: Set<AnyCancellable> = []
    private var playerEvents: Set<AnyCancellable> = []

    public init(onEvent: @escaping @MainActor (RecordingEvent) -> Void) {
        self.onEvent = onEvent
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }.store(in: &playerEvents)
        player.publisher(for: \.currentItem).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.followQueue() }.store(in: &playerEvents)
    }

    /// The time in seconds since the start of the current playlist.
    public var position: TimeInterval {
        if let target { return target }
        let seconds = item?.currentTime().seconds ?? 0
        return seconds.isFinite ? seconds : 0
    }

    /// The length of the current playlist in seconds, or nil while it is not known.
    public var duration: TimeInterval? {
        guard let seconds = item?.duration.seconds, seconds.isFinite else { return nil }
        return seconds
    }

    /// Loads a playlist in place of everything before and goes to `position`. It plays when `play` was called last,
    /// and waits there when `pause` was. A new player waits.
    public func open(_ playlist: URL, at position: TimeInterval = 0) {
        stop()
        self.playlist = playlist
        item = nil
        target = position
        hasEnded = false
        hasFailed = false
        state = nil
        update()
        opening = Task {
            let failure = await check(playlist)
            if Task.isCancelled { return }
            if let failure { return fail(failure) }
            let item = AVPlayerItem(url: playlist)
            follow(item)
            player.replaceCurrentItem(with: item)
        }
    }

    /// Plays this one right after the current one. It takes the place of one that was prepared before. One that
    /// cannot be loaded is dropped, and the current one then ends. After `ended` it comes too late: use `open`.
    public func prepareNext(_ playlist: URL) {
        dropNext()
        preparing = Task {
            // It may be too early while the current playlist is still opening.
            await opening?.value
            guard await check(playlist) == nil, !Task.isCancelled, let item, !hasEnded, !hasFailed else { return }
            let following = AVPlayerItem(url: playlist)
            next = (playlist, following)
            player.insert(following, after: item)
            player.actionAtItemEnd = .advance
        }
    }

    public func play() {
        wantsToPlay = true
        playWhenReady()
        update()
    }

    public func pause() {
        wantsToPlay = false
        player.pause()
        update()
    }

    /// Goes to a time in the current playlist, in seconds.
    public func seek(to position: TimeInterval) {
        target = position
        hasEnded = false
        goToTarget()
        playWhenReady()
        update()
    }

    /// Ends playing and frees the decoder. A second call does nothing.
    public func close() {
        playerEvents = []
        stop()
        playlist = nil
        item = nil
        player.removeAllItems()
    }

    private var isReady: Bool { item?.status == .readyToPlay && !hasFailed }

    private func playWhenReady() {
        if wantsToPlay, isReady, !hasEnded { player.play() }
    }

    private func goToTarget() {
        guard isReady, let item, let target else { return }
        Task {
            let time = CMTime(seconds: target, preferredTimescale: 1000)
            _ = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            // Another seek may have taken its place.
            if self.item === item, self.target == target {
                self.target = nil
                update()
            }
        }
    }

    private func follow(_ item: AVPlayerItem) {
        self.item = item
        itemEvents = []
        item.publisher(for: \.status).receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.statusChanged(status) }.store(in: &itemEvents)
        on(AVPlayerItem.didPlayToEndTimeNotification, of: item) { $0.reachedEnd() }
        on(AVPlayerItem.failedToPlayToEndTimeNotification, of: item) { $0.findReason(hasStopped: true) }
        on(AVPlayerItem.playbackStalledNotification, of: item) { $0.findReason(hasStopped: false) }
        on(AVPlayerItem.newErrorLogEntryNotification, of: item) { $0.findReason(hasStopped: false) }
    }

    private func on(
        _ name: Notification.Name, of item: AVPlayerItem, _ act: @escaping @MainActor (RecordingPlayer) -> Void
    ) {
        NotificationCenter.default.publisher(for: name, object: item).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in if let self { act(self) } }.store(in: &itemEvents)
    }

    private func statusChanged(_ status: AVPlayerItem.Status) {
        switch status {
        case .readyToPlay:
            goToTarget()
            playWhenReady()
            update()
        case .failed: findReason(hasStopped: true)
        default: break
        }
    }

    /// The player went on to the prepared playlist.
    private func followQueue() {
        guard let next, player.currentItem === next.item else { return }
        self.next = nil
        player.actionAtItemEnd = .pause
        checking?.cancel()
        checking = nil
        playlist = next.playlist
        target = nil
        follow(next.item)
        onEvent(.nextStarted)
        update()
    }

    private func reachedEnd() {
        if next != nil { return }
        preparing?.cancel()
        hasEnded = true
        update()
    }

    /// The player does not say what the installation answered, so this asks for the playlist again.
    private func findReason(hasStopped: Bool) {
        guard let playlist, !hasFailed, hasStopped || (checking == nil && player.timeControlStatus != .playing)
        else { return }
        let error = item?.error
        checking?.cancel()
        checking = Task {
            let failure = await check(playlist)
            if Task.isCancelled { return }
            checking = nil
            if let failure {
                fail(failure)
            } else if hasStopped {
                fail(isFromNetwork(error) ? .unreachable : .unplayable)
            }
        }
    }

    private func fail(_ failure: RecordingFailure) {
        target = position
        hasFailed = true
        stop()
        onEvent(.failed(failure))
    }

    /// Ends everything that is still going on. The last picture stays.
    private func stop() {
        opening?.cancel()
        checking?.cancel()
        checking = nil
        itemEvents = []
        dropNext()
        player.pause()
    }

    private func dropNext() {
        preparing?.cancel()
        if let next { player.remove(next.item) }
        next = nil
        // The last picture stays at the end.
        player.actionAtItemEnd = .pause
    }

    private func update() {
        guard playlist != nil, !hasFailed else { return }
        let now = currentState
        if now == state { return }
        state = now
        onEvent(.state(now))
    }

    private var currentState: RecordingState {
        if hasEnded { return .ended }
        if !isReady || target != nil { return .loading }
        switch player.timeControlStatus {
        case .playing: return .playing
        case .paused: return .paused
        default: return .loading
        }
    }
}

private func isFromNetwork(_ error: (any Error)?) -> Bool {
    var current = error as NSError?
    while let error = current {
        if error.domain == NSURLErrorDomain { return true }
        current = error.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return false
}
