import Foundation

/// The search field of a list.
extension ExploreList {
    /// What the empty field says.
    public var searchPrompt: String {
        switch self {
        case .devices: "Hostname, IP or MAC address"
        case .alerts: "Title"
        case .logs, .events: "Text in the message"
        case .traces: "Service or trace ID"
        case .metrics: "Service"
        case .flows: "IP address or network"
        }
    }

    /// What to say under the field while it has this text.
    public func searchNote(for text: String) -> String? {
        switch self {
        case .traces: return "Enter the whole service name."
        case .flows:
            let text = Self.searched(text)
            return text.isEmpty || searchToken(text) != nil
                ? nil : "Enter an IP address or a network such as 192.0.2.0/24."
        default: return nil
        }
    }

    /// The text of the field as a search takes it.
    func normalized(_ text: String) -> String {
        let text = Self.searched(text)
        return self == .traces && Self.isTraceID(text) ? text.lowercased() : text
    }

    /// Nil when the list cannot be searched for this text, which must be `normalized`.
    func searchToken(_ text: String) -> String? {
        func exactly(_ field: String) -> String { "\(field):\(SRQLText.quoted(text))" }
        func containing(_ field: String) -> String { "\(field):\(SRQLText.quoted("%\(text)%"))" }

        guard !text.isEmpty else { return nil }
        switch self {
        case .devices:
            if Self.isAddress(text) || Self.isNetwork(text) { return exactly("ip") }
            if text.contains("."), text.allSatisfy({ $0 == "." || Self.isDigit($0) }) { return containing("ip") }
            return Self.isMAC(text) ? exactly("mac") : containing("hostname")
        case .alerts: return containing("title")
        case .logs: return containing("body")
        case .events: return containing("message")
        case .metrics: return containing("service_name")
        case .traces:
            if Self.isTraceID(text) { return exactly("trace_id") }
            // The server would compare instead, even inside quotes.
            return text.hasPrefix("<") || text.hasPrefix(">") ? nil : exactly("service_name")
        case .flows: return Self.isAddress(text) ? exactly("ip") : Self.isNetwork(text) ? exactly("cidr") : nil
        }
    }

    /// The text that `searchToken` writes as this token. Nil when there is none.
    func searchText(of token: String) -> String? {
        guard let value = SRQLText.value(token) else { return nil }
        let scalars = value.unicodeScalars
        let isPart = scalars.count > 2 && scalars.first == "%" && scalars.last == "%"
        let inner = isPart ? String(scalars.dropFirst().dropLast()) : value
        return [value, inner].first { normalized($0) == $0 && searchToken($0) == token }
    }

    private static func searched(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }

    private static func isHex(_ text: String) -> Bool { text.allSatisfy { $0.isASCII && $0.isHexDigit } }

    static func isTraceID(_ text: String) -> Bool { text.count == 32 && isHex(text) }

    private static func isMAC(_ text: String) -> Bool {
        let digits = text.filter { !":-.".contains($0) }
        return digits.count == 12 && isHex(digits)
    }

    static func isIPv6(_ text: String) -> Bool {
        var bytes = in6_addr()
        return inet_pton(AF_INET6, text, &bytes) == 1
    }

    private static func isIPv4(_ text: String) -> Bool {
        var bytes = in_addr()
        return inet_pton(AF_INET, text, &bytes) == 1
    }

    private static func isAddress(_ text: String) -> Bool { isIPv4(text) || isIPv6(text) }

    private static func isNetwork(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, (1...3).contains(parts[1].count), parts[1].allSatisfy(isDigit),
            let bits = Int(parts[1])
        else { return false }
        return isIPv4(parts[0]) && bits <= 32 || isIPv6(parts[0]) && bits <= 128
    }
}
