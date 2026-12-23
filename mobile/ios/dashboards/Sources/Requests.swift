import Foundation
import ServiceRadarCore

/// The requests of one installation. Calls `onSessionEnded` before one throws `APIError.sessionEnded`.
public struct Requests: Sendable {
    private let client: APIClient
    private let onSessionEnded: @Sendable () -> Void

    public init(client: APIClient, onSessionEnded: @escaping @Sendable () -> Void = {}) {
        self.client = client
        self.onSessionEnded = onSessionEnded
    }

    public func get(_ path: String, query: [String: String] = [:]) async throws(APIError) -> Data {
        do { return try await client.get(path, query: query) } catch { throw noticed(error) }
    }

    public func post(_ path: String, json: some Encodable) async throws(APIError) -> Data {
        do { return try await client.post(path, json: json) } catch { throw noticed(error) }
    }

    /// As `APIClient.response`.
    public func response(
        _ method: HTTPRequest.Method, _ path: String, body: Data? = nil, type: String = APIClient.json,
        maximumBytes: Int = APIClient.maximumResponseBytes
    ) async throws(APIError) -> HTTPResponse {
        do {
            return try await client.response(method, path, body: body, type: type, maximumBytes: maximumBytes)
        } catch { throw noticed(error) }
    }

    func postForFile(
        _ path: String, json: some Encodable, type: String, maximumBytes: Int
    ) async throws(APIError) -> HTTPResponse {
        do {
            return try await client.postForFile(path, json: json, type: type, maximumBytes: maximumBytes)
        } catch { throw noticed(error) }
    }

    private func noticed(_ error: APIError) -> APIError {
        if error == .sessionEnded { onSessionEnded() }
        return error
    }

    /// An ID as part of a path. It must not lead to another path.
    public static func segment(_ id: String) throws(APIError) -> String {
        let isPlain = id.utf8.allSatisfy {
            switch $0 {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                true
            default: false
            }
        }
        guard isPlain, !id.isEmpty else { throw .notFound }
        return id
    }
}
