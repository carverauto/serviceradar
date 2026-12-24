import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// Whatever the server sends, a document that decodes keeps what the screens rely on.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzDocuments(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    let input = Data(UnsafeBufferPointer(start: data, count: size))
    _ = try? FolderPage(document: input)
    _ = try? SearchPage(document: input)
    if let dashboard = try? Dashboard(document: input) {
        checkLayout(of: dashboard.panels)
        precondition(Set(dashboard.panels.map(\.id)).count == dashboard.panels.count)
        precondition(dashboard.panels.allSatisfy { ($0.refreshSeconds ?? 0) <= Panel.longestRefresh })
        if let basemap = dashboard.basemap {
            precondition(basemap.tiles(isDark: true).hasPrefix("https://") && !basemap.attribution.isEmpty)
        }
    }
    if let result = try? PanelResult(document: input) { check(result.data) }
    if let result = try? SRQLResult(document: input) {
        if result.columns.isEmpty { precondition(result.rows.allSatisfy(\.isEmpty)) }
        checkRows(of: result)
    }
    checkAnswers(input)
    return 0
}

private func checkLayout(of panels: [Panel]) {
    precondition(panels.phoneRows.allSatisfy { (1...2).contains($0.count) })
    precondition(panels.phoneRows.joined().count == panels.count)
    precondition(panels.tabletGrid.count == panels.count)
    for layout in panels.tabletGrid.map(\.layout) {
        precondition(layout.x >= 0 && layout.width > 0 && layout.x + layout.width <= PanelLayout.columns)
    }
}

private func check(_ data: PanelData?) {
    switch data {
    case .table(let table): precondition(table.rows.allSatisfy { $0.count == table.columns.count })
    case .pivot(let pivot): precondition(pivot.rows.allSatisfy { $0.cells.count == pivot.columns.count })
    case .gauge(let gauge): precondition(gauge.fraction.map { (0...1).contains($0) } ?? true)
    case .map(let map):
        precondition(map.layers.count <= MapData.maximumLayers)
        if let camera = map.camera {
            precondition((-90...90).contains(camera.latitude) && (-180...180).contains(camera.longitude))
            precondition(camera.zoom >= 0 && camera.zoom <= MapStyle.maxZoom)
        }
    default: break
    }
}
