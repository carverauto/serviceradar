import Foundation
import PropertyBased
import ServiceRadarDashboards
import Testing

@Suite struct GridLinesTests {
    /// The first panel needs more than its rows, and the lines below it move down.
    @Test func aLineMovesOnlyForAPanelThatNeedsIt() throws {
        let layouts = try layouts([(0, 0, 6, 2), (6, 0, 6, 4), (0, 2, 6, 2)])
        #expect(layouts.gridLines(needed: [80, 200, 10], rowHeight: 50) == [0, 50, 100, 150, 200])
        #expect(layouts.gridLines(needed: [130, 200, 10], rowHeight: 50) == [0, 50, 130, 180, 230])
        #expect([PanelLayout]().gridLines(needed: [], rowHeight: 50) == [0])
    }

    @Test func everyPanelGetsTheHeightItNeeds() async {
        let place = zip(Gen.int(in: 0...11), Gen.int(in: 0...12), Gen.int(in: 1...12), Gen.int(in: 2...6))
        await propertyCheck(count: 300, input: zip(place, Gen.int(in: 0...1500)).array(of: 0...10)) { panels in
            let layouts = try layouts(panels.map(\.0))
            let lines = layouts.gridLines(needed: panels.map { Double($0.1) }, rowHeight: 50)
            #expect(Swift.zip(lines, lines.dropFirst()).allSatisfy { $1 - $0 >= 50 })
            for (layout, panel) in Swift.zip(layouts, panels) {
                #expect(lines[layout.y + layout.height] - lines[layout.y] >= Double(panel.1))
            }
        }
    }

    private func layouts(_ places: [(Int, Int, Int, Int)]) throws -> [PanelLayout] {
        let texts = places.map { #"{"x":\#($0.0),"y":\#($0.1),"w":\#($0.2),"h":\#($0.3)}"# }
        return try JSONDecoder().decode([PanelLayout].self, from: Data("[\(texts.joined(separator: ","))]".utf8))
    }
}
