import Foundation
import ServiceRadarCore
import Testing

private let redirect = "com.serviceradar.mobile:/oauth/callback"
/// 32 zero bytes, the state of an attempt whose generator has run out.
private let zeroState = String(repeating: "A", count: 43)

@Suite struct SignInAttemptTests {
    // RFC 7636, appendix B.
    static let verifierBytes: [UInt8] = [
        116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37, 77, 105, 214, 191,
        240, 91, 88, 5, 88, 83, 132, 141, 121,
    ]

    func attempt(deviceName: String = "Test phone") throws -> SignInAttempt {
        var generator = ListedBytes(bytes: Self.verifierBytes)
        return SignInAttempt(
            endpoints: try oauthEndpoints(),
            installationID: try #require(UUID(uuidString: "0F8FAD5B-D9CB-469F-A165-70867728950E")),
            deviceName: deviceName, digest: TestSHA256(), using: &generator)
    }

    @Test func asksForACodeWithPKCE() throws {
        let url = try attempt(deviceName: "Lab + spare & más").authorizationURL
        #expect(url.absoluteString.hasPrefix("https://host01.example.com/oauth/authorize?"))
        // A server reads an unescaped "+" as a space.
        #expect(!url.absoluteString.contains("+"))
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(
            try formFields(query) == [
                "response_type": "code",
                "client_id": "serviceradar-mobile",
                "redirect_uri": redirect,
                "scope": "mobile",
                "state": zeroState,
                "code_challenge": "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
                "code_challenge_method": "S256",
                "installation_id": "0f8fad5b-d9cb-469f-a165-70867728950e",
                "device_name": "Lab + spare & más",
            ])
    }

    @Test(arguments: [
        ("  Lab\n phone\u{7}  ", "Lab phone"),
        (" \n", "Unnamed device"),
        (String(repeating: "é", count: 200), String(repeating: "é", count: 120)),
    ])
    func fitsTheDeviceNameToTheServersRule(name: String, sent: String) throws {
        let query = try #require(try attempt(deviceName: name).authorizationURL.query(percentEncoded: true))
        #expect(try formFields(query)["device_name"] == sent)
    }

    @Test func everyAttemptIsDifferent() throws {
        let endpoints = try oauthEndpoints()
        let installation = UUID()
        let urls = (0..<2).map { _ in
            SignInAttempt(
                endpoints: endpoints, installationID: installation, deviceName: "Test phone", digest: TestSHA256()
            ).authorizationURL
        }
        #expect(urls[0] != urls[1])
    }

    @Test func tradesTheCodeWithItsVerifier() async throws {
        let code = try attempt().authorizationCode(from: "\(redirect)?code=a%2Bb%26c&state=\(zeroState)&later=1")
        let store = MemoryStore()
        let clock = TestClock()
        let transport = StubTransport(
            200,
            body: Data(
                """
                {"access_token":"access-1","token_type":"bearer","expires_in":3600,
                 "refresh_token":"refresh-1","scope":"mobile"}
                """.utf8))
        let session = Session(
            endpoints: try oauthEndpoints(), transport: transport, store: store, now: { clock.now })
        try await session.signIn(with: code)

        let request = try #require(await transport.requests.first)
        #expect(request.url.absoluteString == "https://host01.example.com/oauth/token")
        #expect(request.headers["Content-Type"] == "application/x-www-form-urlencoded")
        #expect(
            try formFields(String(decoding: try #require(request.body), as: UTF8.self)) == [
                "grant_type": "authorization_code",
                "code": "a+b&c",
                "redirect_uri": redirect,
                "client_id": "serviceradar-mobile",
                "code_verifier": "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            ])
        #expect(
            store.tokens
                == TokenPair(accessToken: "access-1", refreshToken: "refresh-1", expiresAt: clock.now + 3600))
    }

    @Test(arguments: [
        ("\(redirect)?code=abc&state=other", SignInError.stateMismatch),
        ("\(redirect)?code=abc", .stateMismatch),
        ("\(redirect)?error=access_denied", .stateMismatch),
        (
            "\(redirect)?error=access_denied&error_description=Not+permitted%21&state=\(zeroState)",
            .refused(error: "access_denied", description: "Not permitted!")
        ),
        ("\(redirect)?state=\(zeroState)", .invalidCallback),
        ("\(redirect)?code=&state=\(zeroState)", .invalidCallback),
        ("\(redirect)?code=abc&error=access_denied&state=\(zeroState)", .invalidCallback),
        ("\(redirect)?code=abc&state=other&state=\(zeroState)", .invalidCallback),
        ("\(redirect)?code=%GG&state=\(zeroState)", .invalidCallback),
        ("\(redirect)?code=abc&state=\(zeroState)#x", .invalidCallback),
        ("\(redirect)/more?code=abc&state=\(zeroState)", .invalidCallback),
        ("com.serviceradar.mobile://oauth/callback?code=abc&state=\(zeroState)", .invalidCallback),
        ("https://host01.example.com/oauth/callback?code=abc&state=\(zeroState)", .invalidCallback),
    ])
    func refusesCallback(callback: String, error: SignInError) throws {
        let attempt = try attempt()
        #expect(throws: error) { try attempt.authorizationCode(from: callback) }
    }

    @Test func refusesAStateThatOnlyLooksEqual() throws {
        // The Kelvin sign equals "K" when Swift compares strings.
        var generator = ListedBytes(bytes: Self.verifierBytes + [0x28])
        let attempt = SignInAttempt(
            endpoints: try oauthEndpoints(), installationID: UUID(), deviceName: "Test phone", digest: TestSHA256(),
            using: &generator)
        let rest = String(repeating: "A", count: 42)
        #expect(throws: Never.self) { try attempt.authorizationCode(from: "\(redirect)?code=abc&state=K\(rest)") }
        #expect(throws: SignInError.stateMismatch) {
            try attempt.authorizationCode(from: "\(redirect)?code=abc&state=%E2%84%AA\(rest)")
        }
    }
}
