import SwiftUI

/// A menu that shows what is chosen.
struct ChoiceMenu<Value: Hashable>: View {
    let name: String
    let choices: [Value]
    let text: (Value) -> String
    let chosen: Binding<Value>

    var body: some View {
        Menu {
            Picker(name, selection: chosen) {
                ForEach(choices, id: \.self) { choice in
                    Text(verbatim: text(choice)).tag(choice)
                }
            }
        } label: {
            Text(verbatim: "\(name): \(text(chosen.wrappedValue))")
        }
        .menuStyle(.button)
    }
}
