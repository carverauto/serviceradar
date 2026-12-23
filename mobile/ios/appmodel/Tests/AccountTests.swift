import ServiceRadarAppModel
import ServiceRadarCore
import Testing

@MainActor @Suite struct AccountTests {
    @Test(arguments: ["Example Operator", "", nil])
    func theAccountAlwaysHasAName(displayName: String?) async throws {
        let device = AppFixture()
        device.network.displayName = displayName
        try await device.signIn(to: "host01.example.com")
        guard case .ready(_, let bootstrap) = device.app.state else { throw CancellationError() }
        #expect(
            bootstrap.account.name
                == (displayName == "Example Operator" ? "Example Operator" : "operator@host01.example.com"))
        #expect(bootstrap.account.email == "operator@host01.example.com")
    }
}
