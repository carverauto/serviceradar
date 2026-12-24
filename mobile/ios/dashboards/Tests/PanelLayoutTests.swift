import Foundation
import PropertyBased
import ServiceRadarDashboards
import Testing

@Suite struct PanelLayoutTests {
    /// Panels named by their place in stored order.
    private func panels(_ specs: [(type: String, layout: String)]) throws -> [Panel] {
        let entries = specs.enumerated().map { index, spec in
            #"{"id":"\#(index)","title":"","type":"\#(spec.type)","layout":\#(spec.layout),"refresh_seconds":0}"#
        }
        let document = """
            {"id":"d","title":"","description":null,"favorite":false,"template":false,"web_path":"/dashboard/d",
             "folder":null,"variables":[],"panels":[\(entries.joined(separator: ","))]}
            """
        return try Dashboard(document: Data(document.utf8)).panels
    }

    private func layout(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> String {
        #"{"x":\#(x),"y":\#(y),"w":\#(w),"h":\#(h)}"#
    }

    @Test func twoValuesThatFollowEachOtherShareARow() throws {
        let panels = try panels([
            ("line", layout(0, 2, 12, 4)), ("stat", layout(4, 0, 4, 2)), ("count", layout(0, 0, 4, 2)),
            ("stat", layout(8, 0, 4, 2)), ("gauge", layout(0, 6, 4, 2)), ("stat", layout(4, 6, 4, 2)),
        ])
        #expect(panels.phoneRows.map { $0.map(\.id) } == [["2", "1"], ["3"], ["0"], ["4"], ["5"]])
    }

    @Test func aPlaceStaysOnTheGrid() throws {
        let panels = try panels([
            ("line", layout(10, -1, 12, 1)), ("line", layout(-3, 5000, 0, 99)), ("line", "{}"),
            ("line", #"{"x":"2","y":3,"w":null,"h":5}"#),
        ])
        #expect(panels.map(\.layout.place) == [[10, 0, 2, 2], [0, 1000, 1, 16], [0, 0, 12, 4], [0, 3, 12, 5]])
    }

    @Test func aCoveredPanelMovesDown() throws {
        let panels = try panels([
            ("line", layout(0, 0, 6, 4)), ("line", layout(3, 2, 6, 4)), ("line", layout(9, 0, 3, 2)),
            ("line", layout(0, 5, 6, 2)),
        ])
        #expect(panels.tabletGrid.map(\.id) == ["0", "2", "1", "3"])
        #expect(panels.tabletGrid.map(\.layout.place) == [[0, 0, 6, 4], [9, 0, 3, 2], [3, 4, 6, 4], [0, 8, 6, 2]])
    }

    @Test func everyPanelIsShownOnceAndInOrder() async {
        let place = zip(Gen.int(in: -2...14), Gen.int(in: -1...12), Gen.int(in: -1...14), Gen.int(in: 0...18))
        let type = Gen<String?>.element(of: ["stat", "count", "line"]).map { $0 ?? "stat" }
        await propertyCheck(count: 500, input: zip(type, place).array(of: 0...14)) { specs in
            let panels = try panels(specs.map { ($0.0, layout($0.1.0, $0.1.1, $0.1.2, $0.1.3)) })

            let rows = panels.phoneRows
            let keys = rows.joined().map { ($0.layout.y, $0.layout.x, Int($0.id)!) }
            #expect(rows.joined().count == panels.count)
            #expect(Swift.zip(keys, keys.dropFirst()).allSatisfy { $0 < $1 })
            #expect(rows.allSatisfy { $0.count == 1 || $0.count == 2 && $0.allSatisfy(\.isValue) })
            // Two rows with one value each would have been one row.
            #expect(!Swift.zip(rows, rows.dropFirst()).contains { ($0 + $1).allSatisfy(\.isValue) && $0.count == 1 })

            let grid = panels.tabletGrid
            #expect(grid.map(\.id) == rows.joined().map(\.id))
            for (index, panel) in grid.enumerated() {
                #expect(!grid[..<index].contains { covers($0.layout, panel.layout) })
            }
            // Only a panel that would cover another one moves, and only down.
            let covered = panels.indices.contains { index in
                panels[..<index].contains { covers($0.layout, panels[index].layout) }
            }
            for panel in grid {
                let authored = panels[Int(panel.id)!].layout
                #expect(panel.layout.x == authored.x && panel.layout.width == authored.width)
                #expect(panel.layout.height == authored.height)
                #expect(covered ? panel.layout.y >= authored.y : panel.layout.y == authored.y)
            }
        }
    }

    /// Whether two places share a cell, by counting cells.
    private func covers(_ a: PanelLayout, _ b: PanelLayout) -> Bool {
        func cells(_ layout: PanelLayout) -> Set<Int> {
            Set(
                (0..<layout.height).flatMap { row in (0..<layout.width).map { (layout.y + row) * 100 + layout.x + $0 } }
            )
        }
        return !cells(a).isDisjoint(with: cells(b))
    }
}

extension PanelLayout {
    var place: [Int] { [x, y, width, height] }
}
