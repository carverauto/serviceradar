import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// The time range and the variables of a dashboard.
struct DashboardInputs: View {
    let open: OpenDashboard

    var body: some View {
        FlowLayout(spacing: Spacing.small, lineSpacing: Spacing.small) {
            ChoiceMenu(
                name: "Time", choices: Optional<TimeRange>.choices, text: { $0.label },
                chosen: Binding(get: { open.inputs.time }, set: { open.setTimeRange($0) }))
            ForEach(open.dashboard.variables, id: \.name) { variable in
                let value = Binding(
                    get: { open.inputs.variables[variable.name] ?? "" },
                    set: { open.setVariable(variable.name, to: $0) })
                if variable.choices.isEmpty {
                    TextValue(variable: variable, value: value)
                } else {
                    ChoiceMenu(
                        name: variable.label, choices: variable.choices, text: DashboardVariable.label(ofChoice:),
                        chosen: value)
                }
            }
        }
        .buttonStyle(.bordered)
        .font(TypeScale.label)
    }
}

private struct ChoiceMenu<Value: Hashable>: View {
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

/// A value the user types.
private struct TextValue: View {
    let variable: DashboardVariable
    let value: Binding<String>
    @State private var isEditing = false
    @State private var text = ""

    var body: some View {
        Button {
            text = value.wrappedValue
            isEditing = true
        } label: {
            Text(verbatim: "\(variable.label): \(value.wrappedValue)")
        }
        .alert(variable.label, isPresented: $isEditing) {
            TextField(variable.label, text: $text)
                .keyboardType(variable.isNumber ? .numbersAndPunctuation : .default)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Apply") { value.wrappedValue = text }
            Button("Cancel", role: .cancel) {}
        }
    }
}
