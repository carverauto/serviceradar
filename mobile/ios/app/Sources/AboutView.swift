import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// The version of the app, and the pages of its maker.
struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        NavigationStack {
            List {
                nameAndVersion
                    .padding(.bottom, Spacing.medium)
                    .pageRows()
                    .listRowSeparator(.hidden)
                ForEach(MakerPage.allCases, id: \.self) { page in
                    MakerPageLink(page: page) {
                        RowLabel(
                            symbol: page.symbol, title: page.title, detail: page.address, ending: "chevron.forward")
                    }
                    .pageRows()
                }
            }
            .screenBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var nameAndVersion: some View {
        let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.medium))
            : AnyLayout(HStackLayout(spacing: 18))
        return layout {
            BrandMark(.tile, size: 88)
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                Text("ServiceRadar").narrow(.pageTitle).lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityAddTraits(.isHeader)
                Text("Version \(info("CFBundleShortVersionString")), build \(info("CFBundleVersion"))")
                    .font(TypeScale.detail)
                    .foregroundStyle(Palette.muted)
            }
        }
    }

    private func info(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }
}
