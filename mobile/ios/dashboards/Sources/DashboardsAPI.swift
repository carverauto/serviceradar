import Foundation
import ServiceRadarCore

/// The dashboard requests of one installation.
public struct DashboardsAPI: Sendable {
    private static let root = "/api/mobile/v1/dashboards"

    private let requests: Requests

    /// Calls `onSessionEnded` before a request throws `APIError.sessionEnded`.
    public init(client: APIClient, onSessionEnded: @escaping @Sendable () -> Void = {}) {
        requests = Requests(client: client, onSessionEnded: onSessionEnded)
    }

    /// One page of a folder, or of the root when the ID is nil.
    public func folder(_ id: String?, page: Int = 0) async throws(APIError) -> FolderPage {
        var query = ["page": String(page)]
        query["folder"] = id
        return try FolderPage(document: await requests.get(Self.root, query: query))
    }

    public func search(_ text: String, page: Int = 0) async throws(APIError) -> SearchPage {
        try SearchPage(document: await requests.get(Self.root + "/search", query: ["q": text, "page": String(page)]))
    }

    /// Returns what the server stored.
    public func setFavorite(
        _ isFavorite: Bool, _ type: DashboardType, id: String
    ) async throws(APIError) -> Bool {
        let change = FavoriteChange(type: type, id: id, favorite: isFavorite)
        let answer = try await requests.post(Self.root + "/favorite", json: change)
        return try Favorite(document: answer).favorite
    }

    /// An authored dashboard, or a package that opens in the app. A template needs the folder it is opened at.
    public func dashboard(
        _ id: String, type: DashboardType = .authored, folder: String?
    ) async throws(APIError) -> Dashboard {
        let query = folder.map { ["folder": $0] } ?? [:]
        var dashboard = try Dashboard(document: await requests.get(Self.path(type, id), query: query))
        dashboard.type = type
        return dashboard
    }

    public func panel(
        _ id: String, of dashboard: Dashboard, inputs: PanelInputs
    ) async throws(APIError) -> PanelResult {
        try PanelResult(
            document: await requests.post(Self.path(id, of: dashboard) + "/data", json: inputs, isRead: true))
    }

    /// The rows of one layer of a map panel.
    public func layer(
        _ id: String, of panel: String, in dashboard: Dashboard, inputs: PanelInputs
    ) async throws(APIError) -> LayerResult {
        let path = try Self.path(panel, of: dashboard) + "/layers/" + Requests.segment(id) + "/data"
        return try LayerResult(
            await requests.postForFile(
                path, json: inputs, type: LayerResult.mediaType, maximumBytes: ArrowTable.maximumBytes))
    }

    private static func path(_ type: DashboardType, _ id: String) throws(APIError) -> String {
        "\(root)/\(type.rawValue)/\(try Requests.segment(id))"
    }

    private static func path(_ panel: String, of dashboard: Dashboard) throws(APIError) -> String {
        try path(dashboard.type, dashboard.id) + "/panels/" + Requests.segment(panel)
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
