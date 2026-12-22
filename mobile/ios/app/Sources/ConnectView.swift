import ServiceRadarCore
import SwiftUI

/// First launch: the user enters the address of their installation.
struct ConnectView: View {
    @State private var input = ""

    private var address: InstallationAddress? { try? InstallationAddress(input) }

    var body: some View {
        Form {
            Section("Installation address") {
                TextField("serviceradar.example.com", text: $input)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let address {
                    Text(address.origin).foregroundStyle(.secondary)
                }
            }
        }
    }
}
