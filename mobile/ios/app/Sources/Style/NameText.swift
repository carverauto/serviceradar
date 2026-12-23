import SwiftUI

/// The name of a device or of a port. One without a space never breaks: when it is too long it loses its middle,
/// because the site stands at its front and the number at its end.
struct NameText: View {
    let name: String

    init(_ name: String) { self.name = name }

    var body: some View {
        Text(verbatim: name).lineLimit(name.contains(" ") ? nil : 1).truncationMode(.middle)
    }
}
