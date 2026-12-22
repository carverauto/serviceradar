import Foundation
import ServiceRadarCore

/// The dashboards of an installation: a root with one folder, and four dashboards everywhere. `d-3` and `d-4` are
/// packages, and `d-4` has a mobile view.
@MainActor final class FakeDashboards {
    nonisolated static let root = "/api/mobile/v1/dashboards"

    var favorites: [String] = ["d-1"]
    /// Every request is answered with this status when it is set.
    var refusal: Int?
    /// The IDs of the panels of every dashboard. The server has no data for them.
    var panels: [String] = []
    /// A search finds nothing.
    var isEmpty = false
    /// What was asked for, without the root of all paths.
    private(set) var requests: [String] = []

    func answer(_ request: HTTPRequest) -> HTTPResponse {
        let path = String(request.url.path.dropFirst(Self.root.count))
        let query = request.url.query().map { "?\($0)" } ?? ""
        requests.append(path + query)
        if let refusal { return HTTPResponse(status: refusal) }
        if path.contains("/panels/") || path.hasPrefix("/package/d-3") { return HTTPResponse(status: 404) }
        return HTTPResponse(status: 200, body: Data(document(path, query, request.body).utf8))
    }

    private func document(_ path: String, _ query: String, _ body: Data?) -> String {
        if path == "/favorite" { return change(body) }
        if path.hasPrefix("/authored/") || path.hasPrefix("/package/") {
            let id = path.split(separator: "/")[1]
            return """
                {"id":"\(id)","title":"Dashboard \(id)","description":null,"favorite":\(favorites.contains(String(id))),
                 "template":false,"web_path":"/dashboard/\(id)","folder":null,"variables":[],
                 "panels":[\(panels.map(panel).joined(separator: ","))]}
                """
        }
        let packages = [entry("d-3", type: "package"), entry("d-4", type: "package", native: true)]
        let all = ([entry("d-1"), entry("d-2")] + packages).joined(separator: ",")
        if path == "/search" { return #"{"folders":[],"dashboards":[\#(isEmpty ? "" : all)],"next_page":null}"# }
        let isRoot = !query.contains("folder=")
        return """
            {"folder":\(isRoot ? "null" : #"{"id":"f-1","title":"SITE01"}"#),"breadcrumbs":[],
             "folders":[{"id":"f-1","title":"SITE01","path":[]}],"dashboards":[\(all)],"templates":[],
             "favorites":[\(isRoot ? favorites.map { entry($0) }.joined(separator: ",") : "")],"next_page":null}
            """
    }

    private func change(_ body: Data?) -> String {
        guard case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: body ?? Data()),
            case .string(let id)? = fields["id"]
        else { return "{}" }
        favorites.removeAll { $0 == id }
        if fields["favorite"] == .bool(true) { favorites.append(id) }
        return #"{"favorite":\#(favorites.contains(id))}"#
    }

    private func panel(_ id: String) -> String {
        #"{"id":"\#(id)","title":"","type":"stat","layout":{},"refresh_seconds":0}"#
    }

    private func entry(_ id: String, type: String = "authored", native: Bool = false) -> String {
        """
        {"type":"\(type)","id":"\(id)","title":"Dashboard \(id)","description":null,
         "favorite":\(favorites.contains(id)),"template":false,"folder_id":null,"path":[],"native":\(native),
         "web_path":"/dashboard/\(id)"}
        """
    }
}
