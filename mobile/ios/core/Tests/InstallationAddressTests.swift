import PropertyBased
import ServiceRadarCore
import Testing

@Suite struct InstallationAddressTests {
    @Test(arguments: [
        ("serviceradar.example.com", "https://serviceradar.example.com"),
        ("  ServiceRadar.Example.com \n", "https://serviceradar.example.com"),
        ("https://serviceradar.example.com:443/", "https://serviceradar.example.com"),
        ("https://serviceradar.example.com/dashboard?tab=1#top", "https://serviceradar.example.com"),
        ("host_01.example.com", "https://host_01.example.com"),
        ("192.0.2.10:8443", "https://192.0.2.10:8443"),
        ("https://[2001:db8::1]:8443", "https://[2001:db8::1]:8443"),
    ])
    func reducesToOrigin(input: String, origin: String) throws {
        #expect(try InstallationAddress(input).origin == origin)
    }

    @Test(arguments: [
        ("   ", InstallationAddress.ParseError.empty),
        ("http://serviceradar.example.com", .insecureScheme),
        ("https://user:secret@serviceradar.example.com", .embeddedCredentials),
        ("https://", .invalid),
        ("serviceradar.example.com:70000", .invalid),
    ])
    func refuses(input: String, error: InstallationAddress.ParseError) {
        #expect(throws: error) { try InstallationAddress(input) }
    }

    @Test(arguments: [
        ("/dashboard/7", "https://host01.example.com/dashboard/7"),
        ("/dashboard/7?folder=f-1&q=%20", "https://host01.example.com/dashboard/7?folder=f-1&q=%20"),
        ("/dashboard/%2e%2e", nil),
        ("/dashboard?a=%2", nil),
        ("/dashboard?a=%zz", nil),
        ("https://host02.example.com/", nil),
        ("//host02.example.com/", nil),
        (".host02.example.com/", nil),
        ("@host02.example.com/", nil),
        ("/dashboard#top", nil),
        ("/dashboard?tab=1#top", nil),
        ("/dashboard?a b", nil),
        ("", nil),
    ])
    func aPageStaysOnTheInstallation(reference: String, url: String?) throws {
        #expect(try InstallationAddress("host01.example.com").pageURL(reference)?.absoluteString == url)
    }

    @Test func pastedPagesShareTheHostsOrigin() async {
        let label = Gen.letterOrNumber.string(of: 1...20)
        let port = Gen.int(in: 1...65535)
        let path = Gen.letterOrNumber.string(of: 0...20)
        await propertyCheck(input: label, port, path) { label, port, path in
            let typed = try InstallationAddress("\(label).example.com:\(port)")
            let pasted = try InstallationAddress("HTTPS://\(label.uppercased()).EXAMPLE.COM:\(port)/\(path)")
            #expect(typed == pasted)
            #expect(try InstallationAddress(typed.origin) == typed)
        }
    }
}
