import Foundation
import Observation
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

/// Several saved installations.
@MainActor @Suite struct InstallationsTests {
    let device = AppFixture()
    var app: AppModel { device.app }
    private let host = "host01.example.com"
    private let otherHost = "host02.example.com"

    @Test func cancellingANewSignInPreservesTheOtherInstallationsTiles() async throws {
        let other = try await device.signIn(to: otherHost)
        let before = device.storage.content.tileDeletions
        app.addInstallation()
        app.addressInput = host
        app.connect()
        try await device.settle()
        device.browser.answer = .deny
        app.signIn()
        try await device.settle()

        #expect(app.list.active?.id == other.id)
        #expect(device.storage.content.tileDeletions == before)
    }

    @Test func aRetriedInstallationBecomesMostRecentWhenSignInSucceeds() async throws {
        let first = try await device.signIn(to: host)
        app.addInstallation()
        app.addressInput = otherHost
        app.connect()
        try await device.settle()
        let provisional = try #require(app.state.installation)
        app.cancelAdding()

        device.clock.advance(by: 10)
        app.open(first)
        try await device.settle()
        try device.shown(host)
        app.addInstallation()
        app.addressInput = otherHost
        app.connect()
        try await device.settle()
        device.clock.advance(by: 10)
        app.signIn()
        try await device.settle()
        let published = try device.shown(otherHost)
        #expect(published.id == provisional.id)
        #expect(published.lastUsed == device.clock.now)

        device.clock.advance(by: 10)
        let third = try await device.signIn(to: "host03.example.com")
        device.relaunch()
        app.start()
        try await device.settle()
        app.remove(third)
        try await device.settle()
        #expect(try device.shown(otherHost).id == provisional.id)
    }

    @Test func aBackgroundPublicationUpdatesLastUsedForReplacementOrder() async throws {
        let first = try await device.signIn(to: host)
        device.clock.advance(by: 10)
        app.addInstallation()
        app.addressInput = otherHost
        app.connect()
        try await device.settle()
        let provisional = try #require(app.state.installation)
        app.cancelAdding()

        device.clock.advance(by: 10)
        _ = try await device.signIn(to: "host03.example.com")

        device.clock.advance(by: 10)
        app.addInstallation()
        app.addressInput = otherHost
        app.connect()
        try await device.settle()
        device.network.isHolding = true
        app.signIn()
        try await device.wait { device.network.heldPaths == ["/oauth/token"] }

        device.clock.advance(by: 10)
        app.open(first)
        device.clock.advance(by: 10)
        device.network.isHolding = false
        try await device.wait { app.list.installations.contains { $0.id == provisional.id } }
        try await device.settle()
        try device.shown(host)
        let published = try #require(app.list.installations.first { $0.id == provisional.id })
        #expect(published.lastUsed == device.clock.now)

        app.remove(first)
        try await device.settle()
        #expect(try device.shown(otherHost).id == provisional.id)
    }

    @Test func anAddressThatIsSavedIsOpenedInsteadOfAddedAgain() async throws {
        let installation = try await device.signIn(to: host)
        try await device.signIn(to: otherHost)
        app.addInstallation()
        app.addressInput = "https://HOST01.example.com:443/dashboard"
        app.connect()
        try await device.settle()
        #expect(try device.shown(host).id == installation.id)
        #expect(app.list.installations.map(\.name) == [host, otherHost])
    }

    @Test func aLateAnswerDoesNotBringBackTheInstallationTheUserLeft() async throws {
        let installation = try await device.signIn(to: host)
        let other = try await device.signIn(to: otherHost)
        device.network.isHolding = true
        app.open(installation)
        try await device.wait { device.network.heldPaths.count == 1 }
        app.open(other)
        try await device.wait { device.network.heldPaths.count == 2 }
        device.network.deliver(1)
        try await device.settle()
        device.network.deliver(0)
        try await device.letLateAnswersArrive()
        try device.shown(otherHost)
    }

    @Test func anAddressTheUserGaveUpIsNotSavedLater() async throws {
        try await device.signIn(to: host)
        app.addInstallation()
        app.addressInput = otherHost
        device.network.isHolding = true
        app.connect()
        try await device.wait { !device.network.heldPaths.isEmpty }
        app.cancelAdding()
        #expect(app.state == .connect && app.addressInput == otherHost)
        app.cancelAdding()
        device.network.isHolding = false
        try await device.settle()
        try await device.letLateAnswersArrive()
        try device.shown(host)
        #expect(app.list.installations.count == 1)
    }

    /// The server accepts a code once, so its tokens must not be lost.
    @Test(arguments: [false, true])
    func aSignInFinishesAfterTheUserOpensAnotherInstallation(isBackEarly: Bool) async throws {
        let other = try await device.signIn(to: otherHost)
        app.addInstallation()
        app.addressInput = host
        app.connect()
        try await device.settle()
        let installation = try #require(app.state.installation)
        #expect(app.list.active == other)
        device.network.isHolding = true
        app.signIn()
        try await device.wait { device.network.heldPaths == ["/oauth/token"] }
        app.open(other)
        if isBackEarly {
            app.open(installation)
            try await device.letLateAnswersArrive()
            device.network.isHolding = false
        } else {
            device.network.isHolding = false
            try await device.wait { device.storage.content.tokens[installation.id] != nil }
            try await device.settle()
            try device.shown(otherHost)
            app.open(installation)
        }
        try await device.settle()
        try device.shown(host)
        #expect(device.browser.opened.count == 2)
    }

    @Test(arguments: [false, true])
    func removingTheActiveInstallationOpensTheOther(isOffline: Bool) async throws {
        let other = try await device.signIn(to: otherHost)
        let installation = try await device.signIn(to: host)
        device.relaunch()
        if isOffline { device.network.set(.offline, for: host) }
        app.start()
        try await device.settle()

        app.remove(installation)
        #expect(app.state == .signingOut(installation))
        try await device.settle()
        try device.shown(otherHost)
        #expect(app.list.installations.map(\.id) == [other.id])
        #expect(Set(device.storage.content.tokens.keys) == [other.id] && device.storage.content.data == [other.id])
        #expect(device.network.hasOpenGrant(at: host) == isOffline)
    }

    /// After a relaunch the app has not talked to the other installation yet.
    @Test(arguments: [false, true])
    func removingAnotherInstallationKeepsTheScreen(isRelaunched: Bool) async throws {
        let other = try await device.signIn(to: otherHost)
        try await device.signIn(to: host)
        if isRelaunched {
            device.relaunch()
            app.start()
            try await device.settle()
        }
        app.remove(other)
        try device.shown(host)
        try await device.settle()
        try device.shown(host)
        #expect(app.list.installations.count == 1)
        #expect(!device.network.hasOpenGrant(at: otherHost))
    }

    @Test func signingOutLeavesNothingButTheAddress() async throws {
        let other = try await device.signIn(to: otherHost)
        let installation = try await device.signIn(to: host)
        app.signOut()
        // The user does not wait for it.
        app.open(other)
        try await device.settle()
        try device.shown(otherHost)
        try await device.wait { !device.network.hasOpenGrant(at: host) }
        #expect(device.storage.content.tokens[installation.id] == nil)
        #expect(device.storage.content.data == [other.id])
        #expect(app.list.installations.map(\.id) == [other.id, installation.id])

        app.signOut()
        try await device.settle()
        #expect(app.state.installation?.id == other.id)
        guard case .signIn(_, nil) = app.state else { return #expect(Bool(false), "\(app.state)") }
    }

    @Test func aSignOutWhileAnEarlierOneIsUnderWayEndsTheNewSession() async throws {
        let other = try await device.signIn(to: otherHost)
        let installation = try await device.signIn(to: host)
        device.network.isHolding = true
        app.signOut()
        try await device.wait { device.network.heldPaths == ["/oauth/revoke"] }
        app.open(other)
        try await letSecondRequestThrough()
        try await device.settle()
        try device.shown(otherHost)
        app.open(installation)
        try await device.settle()
        app.signIn()
        try await letSecondRequestThrough()
        try await letSecondRequestThrough()
        try await device.settle()
        try device.shown(host)
        device.storage.change { $0.data.insert(installation.id) }

        app.signOut()
        try await letSecondRequestThrough()
        try await device.settle()
        #expect(app.state.installation?.id == installation.id)
        guard case .signIn(_, nil) = app.state else { return #expect(Bool(false), "\(app.state)") }
        device.network.deliver(0)
        try await device.letLateAnswersArrive()
        #expect(device.storage.content.tokens[installation.id] == nil)
        #expect(device.storage.content.data == [other.id])
        #expect(!device.network.hasOpenGrant(at: host))
    }

    /// The first held request stays held.
    private func letSecondRequestThrough() async throws {
        try await device.wait { device.network.heldPaths.count == 2 }
        device.network.deliver(1)
    }

    @Test func leavingTheConnectScreenDuringARemovalWaitsForIt() async throws {
        let installation = try await device.signIn(to: host)
        device.network.isHolding = true
        app.remove(installation)
        app.addInstallation()
        app.cancelAdding()
        #expect(app.state == .signingOut(installation))
        device.network.isHolding = false
        try await device.settle()
        #expect(app.state == .connect && app.list.installations.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func anAddressThatIsBeingRemovedCanBeAddedAgain(isRemovalFailing: Bool, savedDuringDiscovery: Bool) async throws {
        let installation: Installation
        if savedDuringDiscovery {
            app.start()
            app.addressInput = host
            app.connect()
            try await device.settle()
            device.network.isHolding = true
            app.signIn()
            try await device.wait { device.network.heldPaths == ["/oauth/token"] }

            // Check the address again before the first sign-in finishes saving it.
            app.addInstallation()
            app.addressInput = host
            app.connect()
            try await device.wait { device.network.heldPaths.count == 2 }
            device.network.deliver(0)
            try await device.wait { app.list.active != nil }
            installation = try #require(app.list.active)
        } else {
            installation = try await device.signIn(to: host)
            device.network.isHolding = true
        }
        if isRemovalFailing { device.storage.lock(.data) }
        app.remove(installation)
        if !savedDuringDiscovery {
            app.addInstallation()
            app.addressInput = host
            app.connect()
        }
        try await device.wait { device.network.heldPaths.count == 2 }
        device.network.deliver(device.network.heldPaths[0] == "/oauth/revoke" ? 1 : 0)
        try await device.letLateAnswersArrive()
        #expect(app.state == .checking(installation.address))
        device.network.isHolding = false
        try await device.settle("stuck at \(app.state)")

        let shown = try #require(app.state.installation)
        #expect(app.list.installations.count == (isRemovalFailing ? 1 : 0))
        #expect((shown.id == installation.id) == isRemovalFailing)
        if isRemovalFailing {
            // Its old data must not appear after the next sign-in.
            #expect(app.state == .failed(.storageUnavailable, during: .open(shown)))
            device.storage.unlock()
            app.retry()
            try await device.settle()
        }
        #expect(app.state.installation?.id == shown.id)
        guard case .signIn(_, nil) = app.state else { return #expect(Bool(false), "\(app.state)") }
        #expect(device.storage.content.tokens.isEmpty && device.storage.content.data.isEmpty)
    }

    @Test func removingTheLastInstallationAsksForAnAddress() async throws {
        app.remove(try await device.signIn(to: host))
        try await device.settle()
        #expect(app.state == .connect)
        device.relaunch()
        app.start()
        #expect(app.state == .connect)
    }

    @Test(arguments: MemoryStorage.Part.allCases)
    func anInstallationThatCannotBeDeletedStaysListed(part: MemoryStorage.Part) async throws {
        let other = try await device.signIn(to: otherHost)
        try await device.signIn(to: host)
        device.storage.lock(part)
        app.remove(other)
        try await device.settle()
        #expect(app.notRemoved == other)
        #expect(app.list.installations.contains(other))

        device.storage.unlock()
        app.remove(other)
        #expect(app.notRemoved == nil)
        try await device.settle()
        #expect(app.list.installations.count == 1 && device.storage.content.tokens[other.id] == nil)
    }

    /// The server cannot be told, but nothing stays on this device.
    @Test(arguments: [false, true])
    func anInstallationIsDeletedAlthoughItsTokensCannotBeRead(isRelaunched: Bool) async throws {
        let other = try await device.signIn(to: otherHost)
        try await device.signIn(to: host)
        if isRelaunched {
            device.relaunch()
            app.start()
            try await device.settle()
        }
        device.storage.change { $0.areTokensUnreadable = true }
        app.remove(other)
        try await device.settle()
        #expect(app.notRemoved == nil && app.list.installations.count == 1)
        #expect(device.storage.content.tokens[other.id] == nil && !device.storage.content.data.contains(other.id))
    }

    @Test func aNewInstallationCanBeRemovedAsSoonAsItIsInTheList() async throws {
        app.start()
        app.addressInput = host
        withObservationTracking {
            _ = app.list
        } onChange: { [app] in
            Task { @MainActor in if let added = app.list.active { app.remove(added) } }
        }
        app.connect()
        try await device.settle()
        app.signIn()
        try await device.settle()
        try await device.letLateAnswersArrive()
        #expect(app.state == .connect && app.list.installations.isEmpty)
    }

    // MARK: The stored list

    nonisolated private static let id = "00000000-0000-4000-8000-000000000001"
    nonisolated private static func entry(id: String = Self.id, address: String = "https://host01.example.com")
        -> String
    {
        #"{"id":"\#(id)","address":"\#(address)","last_used":"2026-12-22T08:00:00Z"}"#
    }
    nonisolated private static func document(version: Int = 1, active: String = "\"\(id)\"", _ entries: String...)
        -> String
    {
        #"{"version":\#(version),"active":\#(active),"installations":[\#(entries.joined(separator: ","))]}"#
    }

    /// The format is fixed: a later version of the app has to read it.
    @Test func readsTheStoredList() async throws {
        device.storage.change { $0.list = Data(Self.document(Self.entry()).utf8) }
        app.start()
        #expect(app.list.active?.id.uuidString == Self.id)
        try await device.settle()
        #expect(app.state == .signIn(try #require(app.list.active), nil))
    }

    @Test(arguments: [
        "", "{}", "[]",
        document(version: 2, entry()),
        document(active: "null", entry()),
        document(active: #""00000000-0000-4000-8000-000000000002""#, entry()),
        document(entry(address: "http://host01.example.com")),
        document(entry(), entry(address: "https://host02.example.com")),
        document(entry(), entry(id: "00000000-0000-4000-8000-000000000002")),
    ])
    func anUnreadableListIsShownAndKept(document: String) async throws {
        let stored = Data(document.utf8)
        let id = UUID()
        device.storage.change {
            $0.list = stored
            $0.data = [id]
        }
        app.start()
        #expect(app.state == .failed(.savedListUnreadable, during: .start))
        app.retry()
        #expect(app.state == .failed(.savedListUnreadable, during: .start))
        #expect(device.storage.content.list == stored && device.storage.content.data == [id])

        app.startOver()
        try await device.settle()
        #expect(app.state == .connect)
        #expect(device.storage.content.list == nil && device.storage.content.data.isEmpty)
    }

    @Test func aLockedDeviceIsNotAnEmptyList() async throws {
        try await device.signIn(to: host)
        device.relaunch()
        device.storage.lock(.list)
        app.start()
        #expect(app.state == .failed(.storageUnavailable, during: .start))
        device.storage.unlock()
        app.retry()
        try await device.settle()
        try device.shown(host)
    }

    @Test func anUnreadableListStaysUntilTheMapTilesAreGone() async throws {
        let stored = Data("[]".utf8)
        device.storage.change { $0.list = stored }
        device.storage.lock(.tiles)
        app.start()
        app.startOver()
        try await device.settle()
        #expect(app.state == .failed(.storageUnavailable, during: .start))
        app.retry()
        #expect(app.state == .failed(.savedListUnreadable, during: .start))
        #expect(device.storage.content.list == stored)

        device.storage.unlock()
        app.startOver()
        try await device.settle()
        #expect(app.state == .connect && device.storage.content.list == nil)
    }
}
