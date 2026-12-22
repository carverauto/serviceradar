import XCTest

/// Temporary: how long a large map takes and how much memory.
final class MeasureTests: XCTestCase {
    @MainActor func testSmall() throws { try open("Site map", rows: "Sites: 8 rows.") }

    @MainActor func testLargeWithClusters() throws { try open("large map", rows: "Points: 20000 rows.") }

    @MainActor func testLargeWithoutClusters() throws { try open("large plain map", rows: "Points: 20000 rows.") }

    @MainActor private func open(_ name: String, rows: String) throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openTab("Dashboards")
        let entry = phone.scroll(to: phone.element(name))
        let options = XCTMeasureOptions()
        options.iterationCount = 1
        let map = phone.labelled("Map. ")
        measure(metrics: [XCTMemoryMetric(application: phone.app)], options: options) {
            MainActor.assumeIsolated {
                let start = Date.now
                entry.tap()
                phone.waitUntil("the rows are here") { map.exists && map.label.contains(rows) }
                print("MEASURE \(name) rows here after \(Date.now.timeIntervalSince(start)) s")
                phone.waitUntil("drawn") { phone.shows(.critical, inMiddleOf: map) }
                print("MEASURE \(name) drawn after \(Date.now.timeIntervalSince(start)) s")
                phone.screenshot("measure-\(name.replacingOccurrences(of: " ", with: "-"))")
                map.pinch(withScale: 3, velocity: 2)
                phone.screenshot("measure-\(name.replacingOccurrences(of: " ", with: "-"))-closer")
                phone.goBack()
                phone.see(phone.app.buttons["Search"])
            }
        }
    }
}
