import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The measures of a device over time, one at a time.
struct DeviceMeasures: View {
    let screen: DeviceScreen
    let page: DevicePage
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side

    var body: some View {
        PartSection("Measures", page.measures, place, retry: screen.retry) { measures in
            if let view = screen.measureView(context), let measure = screen.measure {
                if measures.count > 1 {
                    SegmentChoice(
                        "Measures", measures.map { ($0, shortTitle($0)) },
                        chosen: Binding(get: { measure }, set: { screen.choose($0) })
                    )
                    .padding(.horizontal, side)
                    .padding(.top, Spacing.large)
                    .padding(.bottom, Spacing.medium)
                } else {
                    SectionHeader(view.title)
                }
                OverTime(
                    view: view, context: context, name: place.name, retry: screen.retry,
                    chooseRange: { screen.choose($0) }, chooseMoment: { screen.choose(moment: $0) })
            }
        }
    }

    /// The control has room for one word each.
    private func shortTitle(_ measure: DeviceMeasure) -> String {
        measure.title.replacingOccurrences(of: " (average)", with: "")
    }
}
