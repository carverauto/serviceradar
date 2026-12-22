import ServiceRadarCore

/// The signed-in user, as the account menu shows them.
public struct Account: Equatable, Sendable {
    /// The email address when the user has no display name.
    public let name: String
    public let email: String?
}

extension Bootstrap {
    public var account: Account {
        let email = text("email")
        return Account(name: text("display_name") ?? email ?? "Signed in", email: email)
    }

    /// Tells apart what several users keep on one device.
    var userID: String { text("id") ?? text("email") ?? "" }

    private func text(_ key: String) -> String? {
        guard case .object(let fields) = user, case .string(let value) = fields[key], !value.isEmpty else { return nil }
        return value
    }
}
