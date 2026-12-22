import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

/// The answer for a panel at 10:20 UTC, with JSON for its data or its error.
func panelResult(_ data: String = "null", error: String = "null") throws -> PanelResult {
    let document = """
        {"panel_id":"p","type":"stat","generated_at":"2026-05-04T10:20:30Z","data":\(data),"error":\(error)}
        """
    return try PanelResult(document: Data(document.utf8))
}

/// What a device in Berlin shows.
func panelView(_ state: OpenDashboard.PanelState?) throws -> PanelView {
    let zone = try #require(TimeZone(identifier: "Europe/Berlin"))
    return PanelView(state, Formats(timeZone: zone, locale: Locale(identifier: "de_DE"))) { _ in "Not reachable." }
}

func panelBody(_ data: String) throws -> PanelView.Body {
    try panelView(.init(result: panelResult(data))).body
}
