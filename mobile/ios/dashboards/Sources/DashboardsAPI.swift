import Foundation
import ServiceRadarCore

/// The dashboard requests of one installation.
public struct DashboardsAPI: Sendable {
    private static let root = "/api/mobile/v1/dashboards"

    private let client: APIClient
    private let onSessionEnded: @Sendable () -> Void

    /// Calls `onSessionEnded` before a request throws `APIError.sessionEnded`.
    public init(client: APIClient, onSessionEnded: @escaping @Sendable () -> Void = {}) {
        self.client = client
        self.onSessionEnded = onSessionEnded
    }

    /// One page of a folder, or of the root when the ID is nil.
    public func folder(_ id: String?, page: Int = 0) async throws(APIError) -> FolderPage {
        var query = ["page": String(page)]
        query["folder"] = id
        return try FolderPage(document: await get(Self.root, query: query))
    }

    public func search(_ text: String, page: Int = 0) async throws(APIError) -> SearchPage {
        try SearchPage(document: await get(Self.root + "/search", query: ["q": text, "page": String(page)]))
    }

    /// Returns what the server stored.
    public func setFavorite(
        _ isFavorite: Bool, _ type: DashboardType, id: String
    ) async throws(APIError) -> Bool {
        let change = FavoriteChange(type: type, id: id, favorite: isFavorite)
        let answer = try await post(Self.root + "/favorite", json: change)
        return try Favorite(document: answer).favorite
    }

    /// An authored dashboard. A template needs the folder it is opened at.
    public func dashboard(_ id: String, folder: String?) async throws(APIError) -> Dashboard {
        let path = Self.root + "/authored/" + (try Self.segment(id))
        return try Dashboard(document: await get(path, query: folder.map { ["folder": $0] } ?? [:]))
    }

    public func panel(
        _ id: String, of dashboard: String, inputs: PanelInputs
    ) async throws(APIError) -> PanelResult {
        let path = Self.root + "/authored/" + (try Self.segment(dashboard)) + "/panels/" + (try Self.segment(id))
        return try PanelResult(document: await post(path + "/data", json: inputs))
    }

    private func get(_ path: String, query: [String: String]) async throws(APIError) -> Data {
        do { return try await client.get(path, query: query) } catch { throw noticed(error) }
    }

    private func post(_ path: String, json: some Encodable) async throws(APIError) -> Data {
        do { return try await client.post(path, json: json) } catch { throw noticed(error) }
    }

    private func noticed(_ error: APIError) -> APIError {
        if error == .sessionEnded { onSessionEnded() }
        return error
    }

    /// An ID as part of a path. It must not lead to another path.
    private static func segment(_ id: String) throws(APIError) -> String {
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

    private struct FavoriteChange: Encodable {
        let type: DashboardType
        let id: String
        let favorite: Bool
    }

    private struct Favorite: ServerDocument {
        let favorite: Bool
    }
}
