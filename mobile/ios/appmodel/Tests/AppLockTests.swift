import Foundation
import ServiceRadarAppModel
import Testing

/// The lock on its own. What it keeps back is in the scenario `app_lock.json`.
@MainActor @Suite struct AppLockTests {
    let device = AppFixture()
    var lock: AppLock { device.app.lock }
    var user: PasscodeUser { device.user }

    /// The answer to a question arrives a moment later.
    private func change(to delay: LockDelay?) async throws {
        let count = user.questions.count
        lock.change(to: delay)
        try await answered(after: count)
    }

    private func unlock() async throws {
        let count = user.questions.count
        lock.unlock()
        try await answered(after: count)
    }

    private func answered(after count: Int) async throws {
        try await device.wait { user.questions.count > count }
        try await device.letLateAnswersArrive()
    }

    @Test(arguments: [(299, false), (300, true)])
    func aRestartDoesNotHideHowLongTheAppWasAway(seconds: Int, isLocked: Bool) async throws {
        try await change(to: .fiveMinutes)
        device.app.leftScreen()
        user.time.millis += Int64(seconds) * 1_000
        device.relaunch()
        #expect(lock.isLocked == isLocked)
        #expect(lock.delay == .fiveMinutes)
    }

    @Test func aRestartOfTheDeviceLocks() async throws {
        try await change(to: .fifteenMinutes)
        device.app.leftScreen()
        user.time.boot = "boot-2"
        device.relaunch()
        #expect(lock.isLocked)
    }

    @Test func anAppThatEndedOnTheScreenIsLocked() async throws {
        try await change(to: .fifteenMinutes)
        // The time of an earlier leave does not count any more.
        user.leave(device.app, for: 1)
        #expect(!lock.isLocked)
        device.relaunch()
        #expect(lock.isLocked)
    }

    @Test func anAppTheSystemStartedEarlyDecidesWhenTheUserOpensIt() async throws {
        try await change(to: .fiveMinutes)
        device.app.leftScreen()
        user.time.millis += 60_000
        device.relaunch(isOpened: false)
        user.time.millis += 300_000
        lock.returned()
        #expect(lock.isLocked)
    }

    /// The passcode page can cover the app, and the user can leave while the device still answers.
    @Test(arguments: [(1, false), (3_600, true)])
    func aPassedQuestionDoesNotKeepAnAppOpenThatIsOffTheScreen(seconds: Int, isLocked: Bool) async throws {
        try await change(to: .atOnce)
        user.leave(device.app, for: 1)
        user.whileAsked = { [device] in device.app.leftScreen() }
        try await unlock()
        #expect(!lock.isOpen)
        user.time.millis += Int64(seconds) * 1_000
        lock.returned()
        #expect(lock.isLocked == isLocked)
    }

    @Test func aLockSwitchedOffStaysOffWhenTheQuestionCoversTheApp() async throws {
        try await change(to: .oneMinute)
        user.whileAsked = { [device] in device.app.leftScreen() }
        try await change(to: nil)
        user.time.millis += 3_600_000
        lock.returned()
        #expect(lock.isOpen)
    }

    @Test(arguments: [nil, LockDelay.oneMinute])
    func onlyTheOwnerOfTheDeviceChangesTheLock(before: LockDelay?) async throws {
        if before != nil { try await change(to: before) }
        user.answer = .refused
        try await change(to: before == nil ? .atOnce : nil)
        #expect(lock.delay == before)
        try await change(to: .fifteenMinutes)
        #expect(lock.delay == before)
    }

    @Test func aDeviceWithoutAPasscodeStaysLockedAndSaysWhy() async throws {
        try await change(to: .atOnce)
        user.leave(device.app, for: 1)
        user.answer = .noPasscode
        try await unlock()
        #expect(lock.isLocked)
        #expect(lock.problem == .noPasscode)

        user.answer = .passed
        try await unlock()
        #expect(!lock.isLocked)
        #expect(lock.problem == nil)
    }

    @Test func aLockedAppAsksByItselfOnlyOnce() async throws {
        try await change(to: .atOnce)
        user.answer = .refused
        user.leave(device.app, for: 1)
        lock.shown()
        try await answered(after: 1)
        // The question is gone, so the locked screen is in front again.
        lock.shown()
        try await device.letLateAnswersArrive()
        #expect(user.questions == [.change, .unlock])
        try await unlock()
        #expect(lock.isLocked)
    }

    @Test func aSignInInTheBrowserGetsSomeMinutes() async throws {
        try await change(to: .atOnce)
        device.app.start()
        device.app.addressInput = "host01.example.com"
        device.app.connect()
        try await device.settle()
        device.browser.whileOpen = { [user, device] in user.leave(device.app, for: 299) }
        device.app.signIn()
        try await device.settle()
        #expect(!lock.isLocked)
        try device.shown("host01.example.com")
    }

    @Test(arguments: ["", "{}", #"{"delay_seconds":7}"#, #"{"delay_seconds":60,"open_until":{}}"#])
    func aDamagedSettingLocks(text: String) {
        device.storage.change { $0.lock = Data(text.utf8) }
        device.relaunch()
        #expect(lock.isLocked)
    }

    @Test func aSettingThatCannotBeReadLocksAndIsNotLost() async throws {
        try await change(to: .fifteenMinutes)
        device.storage.change { $0.isLockUnavailable = true }
        device.relaunch()
        #expect(lock.isLocked)
        try await unlock()
        #expect(!lock.isLocked)

        device.storage.change { $0.isLockUnavailable = false }
        user.leave(device.app, for: 1)
        #expect(lock.isLocked)
        try await unlock()
        #expect(lock.delay == .fifteenMinutes)
    }

    @Test(arguments: [nil, LockDelay.oneMinute])
    func aSettingThatCannotBeSavedDoesNotCount(before: LockDelay?) async throws {
        if before != nil { try await change(to: before) }
        device.storage.change { $0.isLockUnavailable = true }
        try await change(to: before == nil ? .atOnce : nil)
        #expect(lock.delay == before)
        #expect(lock.problem == .notSaved)
    }

    @Test func aSettingThatCannotBeSavedIsStillShownWhenTheQuestionCoveredTheApp() async throws {
        try await change(to: .oneMinute)
        device.storage.change { $0.isLockUnavailable = true }
        user.whileAsked = { [device] in device.app.leftScreen() }
        try await change(to: .fifteenMinutes)
        user.time.millis += 1_000
        lock.returned()
        #expect(lock.isOpen)
        #expect(lock.delay == .oneMinute)
        #expect(lock.problem == .notSaved)
    }

    /// The setting is in the list of installations, which a device without any does not have.
    @Test func removingTheLastInstallationSwitchesTheLockOff() async throws {
        let first = try await device.signIn(to: "host01.example.com")
        let second = try await device.signIn(to: "host02.example.com")
        try await change(to: .atOnce)

        device.app.remove(second)
        try await device.settle()
        user.leave(device.app, for: 1)
        #expect(lock.isLocked)
        try await unlock()
        try await device.settle()

        device.app.remove(first)
        try await device.settle()
        #expect(lock.delay == nil)
        user.leave(device.app, for: 1)
        #expect(lock.isOpen)
        device.relaunch()
        #expect(lock.isOpen)
    }
}
