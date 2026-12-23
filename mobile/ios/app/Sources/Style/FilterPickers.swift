import ServiceRadarExplore
import SwiftUI

/// The filters of a list in a menu.
struct FilterPickers: View {
    let groups: [ChipGroup]
    /// Nil when none is.
    let chosen: (ChipGroup) -> String?
    let choose: (String, ChipGroup) -> Void

    var body: some View {
        ForEach(groups.filter { !$0.choices.isEmpty }, id: \.title) { group in
            Picker(
                group.title,
                selection: Binding(get: { chosen(group) ?? group.none }, set: { choose($0, group) })
            ) {
                ForEach([group.none] + group.choices.map(\.title), id: \.self) { Text(verbatim: $0) }
            }
            .pickerStyle(.menu)
        }
    }
}
