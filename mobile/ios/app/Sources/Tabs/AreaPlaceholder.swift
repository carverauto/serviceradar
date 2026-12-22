import ServiceRadarAppModel
import SwiftUI

/// Stands for a screen the app does not have yet, or says why the installation does not offer it.
struct AreaPlaceholder: View {
    let symbol: String
    let title: String
    var access = Access.available

    var body: some View {
        MessageView(symbol: symbol, title: title, message: access.placeholderText) {}
    }
}

extension Access {
    var placeholderText: String {
        switch self {
        case .available: "This part of the app is not ready yet. Use ServiceRadar in the browser."
        case .unavailable(let reason): reason
        case .hidden: ""
        }
    }
}
