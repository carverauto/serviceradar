import Foundation
import ServiceRadarCore

/// The devices, observability data and alerts of an installation.
@MainActor final class FakeExplore {
    /// The rows of the answer to any query, in JSON.
    var rows: [String] = []
    /// Names a page after this one.
    var hasMore = false
    /// Every query is answered with this status and reason when it is set.
    var refusal: (status: Int, reason: String)?
    /// The status that an alert gets from an action.
    var alertStatus = "acknowledged"
    /// The status of the answer to a request for the words of the editor.
    var catalogStatus = 200
    private(set) var catalogRequests = 0
    /// The text of each query, with its limit.
    private(set) var queries: [String] = []
    /// The path of each action on an alert.
    private(set) var actions: [String] = []

    static func alert(_ id: String, status: String = "pending") -> String {
        #"{"id":"\#(id)","title":"Alert \#(id)","status":"\#(status)","device_uid":"d1"}"#
    }

    /// Nil for a request to another part of the installation.
    func answer(_ request: HTTPRequest) -> HTTPResponse? {
        let path = request.url.path
        if path.hasPrefix("/api/mobile/v1/alerts/") {
            actions.append(path)
            let alert = Self.alert(String(path.split(separator: "/")[4]), status: alertStatus)
            return json(#"{"applied":true,"alert":\#(alert)}"#)
        }
        if path == "/api/srql/catalog" {
            catalogRequests += 1
            return json(#"{"control_tokens":["time:"],"entities":{"logs":{}}}"#, status: catalogStatus)
        }
        guard path == "/api/query",
            case .object(let body)? = try? JSONDecoder().decode(JSONValue.self, from: request.body!),
            case .string(let text)? = body["query"], case .integer(let limit)? = body["limit"]
        else { return nil }
        queries.append("\(text) (\(limit))")
        if let refusal { return json(#"{"error":"\#(refusal.reason)"}"#, status: refusal.status) }
        let next = hasMore ? #""next""# : "null"
        return json(#"{"results":[\#(rows.joined(separator: ","))],"pagination":{"next_cursor":\#(next)}}"#)
    }

    private func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }
}
