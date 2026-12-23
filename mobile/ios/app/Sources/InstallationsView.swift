import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// The saved installations: open, add or remove one.
struct InstallationsView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var isConfirmingRemoval = false
    @State private var toRemove: Installation?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.list.installations) { row(for: $0) }
                }
                Section {
                    Button {
                        model.addInstallation()
                        dismiss()
                    } label: {
                        RowLabel(symbol: "plus", title: "Add installation")
                    }
                    .pageRows()
                }
                LockSetting(lock: model.lock)
            }
            .screenBackground()
            .navigationTitle("Installations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Remove this installation?", isPresented: $isConfirmingRemoval, titleVisibility: .visible,
                presenting: toRemove
            ) { installation in
                Button("Remove", role: .destructive) { model.remove(installation) }
            } message: { installation in
                Text("This signs you out of \(installation.name) and deletes its data from this device.")
            }
            .notRemovedAlert(for: model.notRemoved, in: model)
        }
    }

    private func row(for installation: Installation) -> some View {
        let isActive = model.list.active?.id == installation.id
        let isBeingRemoved = model.removing.contains(installation.id)
        return Button {
            if !isActive { model.open(installation) }
            dismiss()
        } label: {
            HStack(spacing: 14) {
                BrandMark(.tile, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(installation.name).font(TypeScale.heading).foregroundStyle(Palette.ink)
                    if isBeingRemoved {
                        Text("Removing").font(TypeScale.caption).foregroundStyle(Palette.muted)
                    } else if isActive {
                        Text("Current").font(TypeScale.caption).foregroundStyle(Palette.muted)
                    }
                }
                Spacer()
                if isActive {
                    Image(systemName: "checkmark").foregroundStyle(Palette.brand).accessibilityHidden(true)
                }
            }
        }
        .disabled(isBeingRemoved)
        .pageRows()
        .swipeActions { removeButton(for: installation).tint(Status.critical.foreground) }
        .contextMenu { removeButton(for: installation) }
    }

    private func removeButton(for installation: Installation) -> some View {
        Button("Remove", systemImage: "trash") {
            toRemove = installation
            isConfirmingRemoval = true
        }
    }
}

extension View {
    /// Says that an installation is still saved, because its data could not be deleted.
    func notRemovedAlert(for installation: Installation?, in model: AppModel) -> some View {
        alert("Not removed", isPresented: .constant(installation != nil), presenting: installation) { _ in
            Button("OK") { model.dismissNotRemoved() }
        } message: { installation in
            Text("The data of \(installation.name) could not be deleted from this device. Try again.")
        }
    }
}
