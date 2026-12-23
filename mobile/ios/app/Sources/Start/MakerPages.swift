import Foundation
import SwiftUI

/// The pages of the maker of the app. They are the same for every installation, also for one that others run.
enum MakerPage: String, CaseIterable {
    case privacy = "serviceradar.cloud/privacy"
    case terms = "serviceradar.cloud/tos"
    case support = "serviceradar.cloud/company/support"

    var address: String { rawValue }

    var title: String {
        switch self {
        case .privacy: "Privacy policy"
        case .terms: "Terms of service"
        case .support: "Support"
        }
    }

    var symbol: String {
        switch self {
        case .privacy: "checkmark.shield"
        case .terms: "doc.text"
        case .support: "lifepreserver"
        }
    }
}

/// Opens a page in the browser, and says when it did not open.
struct MakerPageLink<Label: View>: View {
    let page: MakerPage
    @ViewBuilder let label: () -> Label
    @Environment(\.openURL) private var openURL
    @State private var isPageMissing = false

    var body: some View {
        Button(action: open, label: label)
            .accessibilityRemoveTraits(.isButton)
            .accessibilityAddTraits(.isLink)
            .pageNotOpenedAlert(isPresented: $isPageMissing)
    }

    private func open() {
        guard let url = URL(string: "https://" + page.address) else {
            isPageMissing = true
            return
        }
        openURL(url) { isOpen in isPageMissing = !isOpen }
    }
}

extension View {
    func pageNotOpenedAlert(isPresented: Binding<Bool>) -> some View {
        alert("Page not opened", isPresented: isPresented) {
            Button("OK") {}
        } message: {
            Text("The page could not be opened. Try again.")
        }
    }
}
