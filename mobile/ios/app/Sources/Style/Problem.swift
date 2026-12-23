import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// Why something is not here, and a button that asks for it again. Without either there is nothing.
struct Problem: View {
    let text: String?
    let retry: (() -> Void)?

    var body: some View {
        if let text { Text(text).font(TypeScale.body).foregroundStyle(Palette.muted) }
        if let retry { Button("Try again") { retry() }.foregroundStyle(Palette.brand) }
    }
}

extension View {
    /// Shows a problem above a list, because the user can be at its end when the next page fails.
    func notice(_ text: String?, retry: (() -> Void)?) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            if let text {
                VStack(alignment: .leading, spacing: Spacing.small) { Problem(text: text, retry: retry) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.medium)
                    .background(Palette.canvas)
            }
        }
    }
}

/// The end of a list that has more pages. Loads the next one when the user gets there.
struct NextPage<Page: ResultPage>: View {
    let list: PagedList<Page>

    var body: some View {
        ProgressView()
            .accessibilityLabel("Loading")
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            // For each page, and again when a refresh took the place of the request for it.
            .id(list.pages.count)
            .task(id: list.phase) { await list.loadMore() }
    }
}
