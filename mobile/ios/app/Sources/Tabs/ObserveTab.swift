import ServiceRadarAppModel
import SwiftUI

/// Leaves out the part the user may not use.
struct ObserveTab: View {
    let observability: Access
    let flows: Access

    var body: some View {
        List {
            if observability != .hidden {
                Section("Logs, metrics and events") { Text(observability.placeholderText) }
            }
            if flows != .hidden {
                Section("Flows") { Text(flows.placeholderText) }
            }
        }
    }
}
