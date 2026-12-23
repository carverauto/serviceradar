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
    /// Whether the menu is a whole row of a list, which then opens it wherever it is touched.
    var isRow = false

    var body: some View {
        Menu {
            Picker(name, selection: chosen) {
                ForEach(choices, id: \.self) { choice in
                    Text(verbatim: text(choice)).tag(choice)
                }
            }
        } label: {
            let label = Text(verbatim: chosen.wrappedValue == none ? name : "\(name): \(text(chosen.wrappedValue))")
            if isRow {
                HStack(spacing: Spacing.small) {
                    label
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").foregroundStyle(Palette.muted).accessibilityHidden(
                        true)
                }
                .contentShape(.rect)
            } else {
                label
            }
        }
        .menuStyle(.button)
    }
}

/// The time range as a row of its own.
struct TimeRow: View {
    let time: TimeRange
    let choose: @MainActor (TimeRange) -> Void

    var body: some View {
        TimeMenu(time: time, isRow: true, choose: choose).buttonStyle(.borderless).font(TypeScale.label)
    }
}

/// The time range of a list or of charts.
struct TimeMenu: View {
    let time: TimeRange
    var isRow = false
    let choose: @MainActor (TimeRange) -> Void

    var body: some View {
        ChoiceMenu(
            name: "Time", choices: TimeRange.allCases, text: { Optional($0).label },
            chosen: Binding(get: { time }, set: { choose($0) }), isRow: isRow)
    }
}
