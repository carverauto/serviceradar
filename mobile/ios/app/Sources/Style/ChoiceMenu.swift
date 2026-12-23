import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// A menu that shows what is chosen.
struct ChoiceMenu<Value: Hashable>: View {
    let name: String
    let choices: [Value]
    let text: (Value) -> String
    let chosen: Binding<Value>
    /// A choice that changes nothing. The menu shows only its name for it.
    var none: Value?

    var body: some View {
        Menu {
            Picker(name, selection: chosen) {
                ForEach(choices, id: \.self) { choice in
                    Text(verbatim: text(choice)).tag(choice)
                }
            }
        } label: {
            Text(verbatim: chosen.wrappedValue == none ? name : "\(name): \(text(chosen.wrappedValue))")
        }
        .menuStyle(.button)
    }
}

/// The time range of a list or of charts.
struct TimeMenu: View {
    let time: TimeRange
    let choose: @MainActor (TimeRange) -> Void

    var body: some View {
        ChoiceMenu(
            name: "Time", choices: TimeRange.allCases, text: { Optional($0).label },
            chosen: Binding(get: { time }, set: { choose($0) }))
    }
}
