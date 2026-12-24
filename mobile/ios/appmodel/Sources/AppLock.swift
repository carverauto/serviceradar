import Foundation
import Observation

/// How long the app may be off the screen before it locks. The raw values are seconds.
public enum LockDelay: Int, CaseIterable, Codable, Sendable {
    case atOnce = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
}

/// A time that no change of the date can move. `millis` also count while the device sleeps, and start
/// again with the device. `boot` is another one after each start.
public struct DeviceTime: Equatable, Codable, Sendable {
    public var boot: String
    public var millis: Int64

    public init(boot: String, millis: Int64) {
        self.boot = boot
        self.millis = millis
    }
}

/// What the user is asked for, as the device shows it.
public enum LockQuestion: Sendable { case unlock, change }

public enum LockProblem: Sendable { case noPasscode, notSaved }

public enum AuthenticationAnswer: Sendable { case passed, refused, noPasscode }

/// The device asks for a face, a fingerprint or its passcode.
@MainActor public protocol DeviceAuthentication {
    func ask(_ question: LockQuestion) async -> AuthenticationAnswer
}

/// Keeps the setting of the lock. It may not enter a backup.
public protocol LockStorage: Sendable {
    /// Nil when the lock is off. Throws when there is a setting that cannot be read now.
    func loadLock() throws -> Data?
    /// Nil deletes it.
    func saveLock(_ document: Data?) throws
}

/// Hides the app from others who hold the device. Off until the user switches it on.
///
/// It is one setting for all installations, stored with the time until which the app opens without
/// asking. Whatever cannot be read or compared counts as locked.
@MainActor @Observable
public final class AppLock {
    enum State {
        case open
        /// Off the screen. Whether it locks is decided when it comes back.
        case away
        case locked
    }

    /// What the user can choose. Nil is off.
    public static let choices: [LockDelay?] = [nil] + LockDelay.allCases

    /// A sign-in gets some minutes in the browser, so that it does not end at a locked app.
    private static let signInSeconds = 300
    /// Enough for the page of the passcode to close, when it covered the app.
    private static let passcodePageSeconds = 5

    private struct Waiter {
        let id: UUID
        let goOn: CheckedContinuation<Void, Never>
    }

    private var state = State.open {
        didSet {
            guard state == .open else { return endReads() }
            for waiter in waiting { waiter.goOn.resume() }
            waiting = []
        }
    }
    /// Nil while the lock is off.
    public private(set) var delay: LockDelay?
    /// Why the last `unlock` or `change` was not possible.
    public private(set) var problem: LockProblem?

    /// Set while the app is off the screen.
    @ObservationIgnored private var openUntil: DeviceTime?
    @ObservationIgnored private var isOnScreen = false
    /// There is a setting that could not be read, so `delay` is not what the user chose.
    @ObservationIgnored private var isUnread = false
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var hasAsked = false
    @ObservationIgnored private var waiting: [Waiter] = []
    /// The requests under way that can be sent again. Each entry gives one up.
    @ObservationIgnored private var reads: [UUID: @Sendable () -> Void] = [:]

    @ObservationIgnored private let storage: any LockStorage
    @ObservationIgnored private let now: () -> DeviceTime
    @ObservationIgnored private let authentication: any DeviceAuthentication

    public init(
        storage: any LockStorage, now: @escaping () -> DeviceTime, authentication: any DeviceAuthentication
    ) {
        self.storage = storage
        self.now = now
        self.authentication = authentication
        load()
    }

    /// With a setting the first return decides: the system may start the app long before the user opens it.
    private func load() {
        let saved: LockDocument?
        do {
            saved = try storage.loadLock().map(LockDocument.init(document:))
            isUnread = false
        } catch {
            saved = .unreadable
            isUnread = true
        }
        delay = saved?.delay
        openUntil = saved?.openUntil
        state = saved == nil ? .open : .away
    }

    public var isLocked: Bool { state == .locked }
    /// False also while the app is off the screen, unless the lock is off.
    public var isOpen: Bool { state == .open }

    /// Waits while the app is locked or off the screen, unless the calling task is cancelled. All work and every
    /// request of the app start with it. A request that changes something may still be under way when the app locks.
    func opened() async {
        while !isOpen, !Task.isCancelled {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append(Waiter(id: id, goOn: $0)) }
            } onCancel: {
                Task { @MainActor in self.stopWaiting(id) }
            }
        }
    }

    private func stopWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).goOn.resume()
    }

    /// Reads from a server when the lock is open. Gives up when the app leaves the screen, and starts again when the
    /// lock is open.
    ///
    /// The system can stop an app that is off the screen at any moment. What such an app has not sent yet would go
    /// out when the user comes back, before the lock is open.
    public func reading<Answer: Sendable>(
        _ read: @escaping @Sendable () async throws -> Answer
    ) async throws -> Answer {
        while true {
            await opened()
            // The user may have come back to something newer.
            try Task.checkCancellation()
            if let answer = await whileOpen(read) { return try answer.get() }
        }
    }

    /// Nil when it was given up.
    private func whileOpen<Answer: Sendable>(
        _ read: @escaping @Sendable () async throws -> Answer
    ) async -> Result<Answer, any Error>? {
        guard isOpen else { return nil }
        let id = UUID()
        let request = Task {
            // The app may leave before the task has started.
            try Task.checkCancellation()
            return try await read()
        }
        reads[id] = { request.cancel() }
        let answer = await withTaskCancellationHandler {
            await request.result
        } onCancel: {
            request.cancel()
        }
        let isGivenUp = reads.removeValue(forKey: id) == nil
        if isGivenUp, case .failure = answer { return nil }
        return answer
    }

    private func endReads() {
        let ending = reads.values
        reads = [:]
        for giveUp in ending { giveUp() }
    }

    /// The app has left the screen.
    func left(isSigningIn: Bool) {
        isOnScreen = false
        guard let delay, isOpen else { return }
        goAway(for: isSigningIn ? max(delay.rawValue, Self.signInSeconds) : delay.rawValue)
        saveTime()
    }

    private func goAway(for seconds: Int) {
        state = .away
        var end = now()
        end.millis += Int64(seconds) * 1_000
        openUntil = end
    }

    /// The app is on the screen, again or for the first time.
    public func returned() {
        isOnScreen = true
        if state == .away { decide() }
    }

    private func decide() {
        let now = now()
        let isStillOpen = openUntil.map { $0.boot == now.boot && now.millis < $0.millis } ?? false
        hasAsked = false
        if problem == .noPasscode { problem = nil }
        if isStillOpen { open() } else { state = .locked }
    }

    /// An app that ends on the screen asks when it starts again.
    private func open() {
        state = .open
        guard openUntil != nil else { return }
        openUntil = nil
        saveTime()
    }

    /// The owner is here. The question may have covered the app, or the user left before its answer arrived.
    private func passed() {
        if let delay, !isOnScreen {
            goAway(for: max(delay.rawValue, Self.passcodePageSeconds))
        } else {
            open()
        }
    }

    /// The locked screen is in front. Asks without a tap, but only once, as the user may say no.
    public func shown() {
        guard isLocked, !hasAsked else { return }
        hasAsked = true
        unlock()
    }

    public func unlock() {
        if isLocked { ask(.unlock) {} }
    }

    /// Nil switches the lock off.
    public func change(to delay: LockDelay?) {
        guard delay != self.delay else { return }
        ask(.change) { [self] in
            let before = self.delay
            self.delay = delay
            openUntil = nil
            guard !save() else { return }
            self.delay = before
            problem = .notSaved
        }
    }

    /// After the last installation there is nothing to hide, and no screen left that has the setting.
    func switchOff() {
        guard let before = delay else { return }
        delay = nil
        if save() {
            openUntil = nil
            state = .open
        } else {
            delay = before
        }
    }

    public func dismissProblem() { problem = nil }

    private func ask(_ question: LockQuestion, onPassed: @escaping @MainActor () -> Void) {
        guard !isAsking else { return }
        isAsking = true
        problem = nil
        Task {
            switch await authentication.ask(question) {
            case .passed:
                if isUnread { load() }
                onPassed()
                passed()
            case .refused: break
            case .noPasscode: problem = .noPasscode
            }
            isAsking = false
        }
    }

    /// After a failure the time from before counts, which is at most that of one more leave.
    private func saveTime() {
        // It would replace the setting of the user.
        if !isUnread { _ = save() }
    }

    private func save() -> Bool {
        do {
            try storage.saveLock(delay.map { try LockDocument(delay: $0, openUntil: openUntil).document() })
            isUnread = false
            return true
        } catch {
            return false
        }
    }
}
