import Foundation
import ServiceRadarCore

/// A whole JSON answer of the server.
public protocol ServerDocument: Decodable, Sendable {}

extension ServerDocument {
    public init(document: Data) throws(APIError) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            return try Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
        }
        guard let value = try? decoder.decode(Self.self, from: document) else { throw .unexpected(status: nil) }
        self = value
    }
}

/// A text with a fixed set of meanings. One that is newer than this app reads as `fallback`.
public protocol OpenEnum: RawRepresentable<String>, Decodable, Sendable {
    static var fallback: Self { get }
}

extension OpenEnum {
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .fallback
    }
}
