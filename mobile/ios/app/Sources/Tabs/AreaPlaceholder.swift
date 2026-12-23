import ServiceRadarAppModel
import SwiftUI

/// Says why the installation does not offer a part of the app.
struct AreaPlaceholder: View {
    let symbol: String
    let title: String
    let access: Access

    var body: some View {
        MessageView(symbol: symbol, title: title, message: access.placeholderText) {}
    }
}

extension Access {
    var placeholderText: String {
        switch self {
        case .unavailable(let reason): reason
        case .available, .hidden: ""
        }
    }
}
