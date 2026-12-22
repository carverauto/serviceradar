import ServiceRadarAppModel
import ServiceRadarDesign
import SwiftUI

/// Leaves out the part the user may not use.
struct ObserveTab: View {
    let observability: Access
    let flows: Access

    var body: some View {
        List {
            if observability != .hidden {
                Section("Logs, metrics and events") {
                    Text(observability.placeholderText).listRowBackground(Palette.surface)
                }
            }
            if flows != .hidden {
                Section("Flows") { Text(flows.placeholderText).listRowBackground(Palette.surface) }
            }
        }
        .screenBackground()
    }
}
