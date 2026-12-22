import Foundation
import ServiceRadarCore

/// A whole JSON answer of the server.
public protocol ServerDocument: Decodable, Sendable {}

extension ServerDocument {
    public init(document: Data) throws(APIError) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let date = Date(serverText: try container.decode(String.self)) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a time")
        }
        guard let value = try? decoder.decode(Self.self, from: document) else { throw .unexpected(status: nil) }
        self = value
    }
}

extension Date {
    /// Reads a time as the server writes it.
    public init?(serverText text: String) {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))
        guard let date = try? style.parse(text) else { return nil }
        self = date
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
