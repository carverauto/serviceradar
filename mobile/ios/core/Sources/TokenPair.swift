import Foundation

/// The credentials of one signed-in installation.
public struct TokenPair: Codable, Equatable, Sendable {
    public let accessToken: String
    /// Nil when the server allows no refresh. The session then ends with the access token.
    public let refreshToken: String?
    public let expiresAt: Date

    public init(accessToken: String, refreshToken: String?, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

// Tokens must never reach a log.
extension TokenPair: CustomStringConvertible {
    public var description: String { "TokenPair(expires \(expiresAt))" }
}

/// Keeps the tokens of one installation in protected platform storage.
///
/// `save` replaces the whole pair at once or fails, and returns only when the new
/// pair would survive the app being stopped.
public protocol TokenStore: Sendable {
    func load() throws -> TokenPair?
    func save(_ tokens: TokenPair) throws
    func clear() throws
}
