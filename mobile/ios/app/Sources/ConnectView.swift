import Accessibility
import ServiceRadarAppModel
import ServiceRadarDesign
import SwiftUI

/// The user enters the address of an installation.
struct ConnectView: View {
    @Bindable var model: AppModel

    private var isChecking: Bool {
        if case .checking = model.state { return true }
        return false
    }

    private var problem: String? {
        if let problem = model.addressProblem { return problem.message }
        guard case .failed(let failure, let step) = model.state else { return nil }
        return failure.message(for: step.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("serviceradar.example.com", text: $model.addressInput)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { model.connect() }
                        .disabled(isChecking)
                        .accessibilityLabel("Installation address")
                        .listRowBackground(Palette.surface)
                } header: {
                    Text("Installation address")
                } footer: {
                    if let problem {
                        Label(problem, systemImage: Status.critical.symbol).foregroundStyle(Status.critical.foreground)
                    } else {
                        Text("The address you use to open ServiceRadar in the browser.")
                    }
                }
                Section {
                    Button {
                        model.connect()
                    } label: {
                        HStack {
                            Text(isChecking ? "Checking the address" : "Connect")
                            Spacer()
                            if isChecking { ProgressView() }
                        }
                    }
                    .foregroundStyle(Palette.brand)
                    .disabled(isChecking || model.addressInput.isEmpty)
                    .listRowBackground(Palette.surface)
                }
            }
            .screenBackground()
            .navigationTitle(model.list.active == nil ? "ServiceRadar" : "Add installation")
            .toolbar {
                if isChecking || model.list.active != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { model.cancelAdding() }
                    }
                }
            }
        }
        .onChange(of: problem) {
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
    }
}
