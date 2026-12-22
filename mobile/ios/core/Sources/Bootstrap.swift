import Foundation

/// What the signed-in user can do on this installation.
public struct Bootstrap: Equatable, Sendable {
    public struct Feature: Decodable, Equatable, Sendable {
        /// May name a feature this app does not know. Such features are kept and not shown.
        public let id: String
        public let available: Bool
        /// Why the feature is unavailable, as a code.
        public let reason: String?
    }

    public let user: JSONValue
    public let permissions: Set<String>
    public let features: [Feature]
    public let homeDashboard: JSONValue?

    init(document: Data) throws(APIError) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        // Checked before the rest, whose shape may differ at another level.
        guard let level = try? decoder.decode(Header.self, from: document).apiLevel else {
            throw .unexpected(status: nil)
        }
        if let mismatch = APILevelMismatch(level: level) { throw .incompatible(mismatch) }

        guard let body = try? decoder.decode(Body.self, from: document) else { throw .unexpected(status: nil) }
        user = body.user
        permissions = Set(body.permissions.compactMap(\.value))
        features = body.features.compactMap(\.value)
        homeDashboard = body.homeDashboard
    }

    private struct Header: Decodable {
        let apiLevel: Int
    }

    private struct Body: Decodable {
        let user: JSONValue
        let permissions: [Entry<String>]
        let features: [Entry<Feature>]
        let homeDashboard: JSONValue?
    }

    /// A list entry, nil when it is malformed. One bad entry must not cost the user the app.
    private struct Entry<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: any Decoder) {
            value = try? Value(from: decoder)
        }
    }
}
