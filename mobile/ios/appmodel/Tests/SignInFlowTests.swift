import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Testing

@MainActor @Suite struct SignInFlowTests {
    let device = AppFixture()
    var app: AppModel { device.app }

    @Test func aNewUserEntersAnAddressAndSignsIn() async throws {
        app.start()
        #expect(app.state == .connect)

        app.addressInput = "host01.example.com"
        app.connect()
        #expect(app.state == .checking(try InstallationAddress("host01.example.com")))
        try await device.settle()
        let installation = try #require(app.state.installation)
        #expect(app.state == .signIn(installation, nil))
        #expect(app.list.installations.isEmpty && device.storage.content.list == nil)

        app.signIn()
        #expect(app.state == .signingIn(installation))
        try await device.settle()
        try device.shown("host01.example.com")
        #expect(app.list.active == installation && device.storage.content.list != nil)
        #expect(device.browser.parameter("installation_id") == installation.id.uuidString.lowercased())
    }

    @Test func textThatIsNoAddressStaysOnTheConnectScreen() {
        app.start()
        app.addressInput = "http://host01.example.com"
        app.connect()
        #expect(app.state == .connect)
        #expect(app.addressProblem == .insecureScheme)
        app.addressInput = "https://host01.example.com"
        #expect(app.addressProblem == nil)
    }

    @Test(arguments: [
        (FakeNetwork.Condition.otherProduct, AppFailure.notServiceRadar),
        (.apiLevel(2), .appTooOld),
        (.apiLevel(0), .serverTooOld),
        (.unavailable("passive_proxy"), .signInUnavailable(.passiveProxy)),
        (.offline, .offline),
        (.untrusted, .untrustedCertificate),
        (.busy, .serverUnavailable(retryAfter: 30)),
    ])
    func anAddressThatCannotBeUsedIsNotSaved(condition: FakeNetwork.Condition, failure: AppFailure) async throws {
        app.start()
        device.network.set(condition, for: "host01.example.com")
        app.addressInput = "host01.example.com"
        app.connect()
        try await device.settle()
        #expect(app.state == .failed(failure, during: .check(try InstallationAddress("host01.example.com"))))
        #expect(app.list.installations.isEmpty && device.storage.content.list == nil)

        // The message goes away when the user changes the address.
        app.addressInput = "host02.example.com"
        #expect(app.state == .connect)
        app.addressInput = "host01.example.com"
        app.connect()
        try await device.settle()

        device.network.set(.working, for: "host01.example.com")
        app.retry()
        try await device.settle()
        #expect(app.state == .signIn(try #require(app.state.installation), nil))
    }

    @Test(arguments: [
        (FakeBrowser.Answer.close, SignInNotice?.none),
        (.deny, nil),
        (.fail, .notAccepted),
        (.forge, .notAccepted),
        (.missing, .noBrowser),
    ])
    func aSignInThatDoesNotFinishCanBeRepeated(answer: FakeBrowser.Answer, notice: SignInNotice?) async throws {
        app.start()
        app.addressInput = "host01.example.com"
        app.connect()
        try await device.settle()
        device.browser.answer = answer
        app.signIn()
        try await device.settle()
        #expect(app.state == .signIn(try #require(app.state.installation), notice))
        #expect(device.storage.content.tokens.isEmpty)
        #expect(app.list.installations.isEmpty && device.storage.content.list == nil)

        device.browser.answer = .approve
        app.signIn()
        try await device.settle()
        try device.shown("host01.example.com")
    }

    @Test func aProvisionalInstallationReturnsToEditableConnect() async throws {
        app.start()
        app.addressInput = "host01.example.com"
        app.connect()
        try await device.settle()
        device.browser.answer = .close
        app.signIn()
        try await device.settle()
        #expect(app.state == .signIn(try #require(app.state.installation), nil))

        app.addressInput = ""
        app.cancelAdding()
        #expect(app.state == .connect && app.addressInput == "host01.example.com")
        #expect(app.list.installations.isEmpty)

        app.connect()
        try await device.settle()
        device.browser.answer = .approve
        device.storage.lock(.tokens)
        app.signIn()
        try await device.settle()
        guard case .failed(.storageUnavailable, during: .open) = app.state else {
            return #expect(Bool(false), "\(app.state)")
        }

        app.addressInput = ""
        app.cancelAdding()
        #expect(app.state == .connect && app.addressInput == "host01.example.com")
        #expect(app.list.installations.isEmpty)
    }

    @Test func aCodeTheServerRefusesIsNotAnEndedSession() async throws {
        app.start()
        app.addressInput = "host01.example.com"
        app.connect()
        try await device.settle()
        device.network.isHolding = true
        app.signIn()
        try await device.wait { !device.network.heldPaths.isEmpty }
        device.network.revokeAll(at: "host01.example.com")
        device.network.isHolding = false
        try await device.settle()
        #expect(app.state == .signIn(try #require(app.state.installation), .notAccepted))
    }
}
