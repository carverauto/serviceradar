import Foundation
import ServiceRadarCore

/// The dashboards of an installation: a root with one folder, and three dashboards everywhere.
@MainActor final class FakeDashboards {
    nonisolated static let root = "/api/mobile/v1/dashboards"

    var favorites: [String] = ["d-1"]
    /// Every request is answered with this status when it is set.
    var refusal: Int?
    /// A search finds nothing.
    var isEmpty = false
    /// What was asked for, without the root of all paths.
    private(set) var requests: [String] = []

    func answer(_ request: HTTPRequest) -> HTTPResponse {
        let path = String(request.url.path.dropFirst(Self.root.count))
        let query = request.url.query().map { "?\($0)" } ?? ""
        requests.append(path + query)
        if let refusal { return HTTPResponse(status: refusal) }
        return HTTPResponse(status: 200, body: Data(document(path, query, request.body).utf8))
    }

    private func document(_ path: String, _ query: String, _ body: Data?) -> String {
        if path == "/favorite" { return change(body) }
        if path.hasPrefix("/authored/") {
            let id = String(path.dropFirst("/authored/".count))
            return """
                {"id":"\(id)","title":"Dashboard \(id)","description":null,"favorite":\(favorites.contains(id)),
                 "template":false,"web_path":"/dashboard/\(id)","folder":null,"variables":[],"panels":[]}
                """
        }
        let all = [entry("d-1"), entry("d-2"), entry("d-3", type: "package")].joined(separator: ",")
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

    private func entry(_ id: String, type: String = "authored") -> String {
        """
        {"type":"\(type)","id":"\(id)","title":"Dashboard \(id)","description":null,
         "favorite":\(favorites.contains(id)),"template":false,"folder_id":null,"path":[],
         "web_path":"/dashboard/\(id)"}
        """
    }
}
