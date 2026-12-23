import ServiceRadarDesign
import SwiftUI

/// Numbers with a name each. All bars end before the edge of the screen, where a bar would mean that it goes on.
public struct CountBars: View {
    public struct Item: Equatable, Identifiable, Sendable {
        public let name: String
        let count: Int
        /// The number as it is written.
        let text: String
        public var id: String { name }

        public init(name: String, count: Int, text: String) {
            self.name = name
            self.count = count
            self.text = text
        }
    }

    let items: [Item]
    let isFault: Bool
    @Environment(\.tone) private var tone
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    /// `isFault` when the numbers count what does not answer.
    public init(_ items: [Item], isFault: Bool = true) {
        self.items = items
        self.isFault = isFault
    }

    public var body: some View {
        if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Spacing.small) {
                ForEach(items) { item in
                    Text("\(item.name): \(item.text)").font(TypeScale.body)
                }
            }
            .padding(.horizontal, side)
        } else {
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(items) { item in
                    GridRow {
                        Text(item.name).font(TypeScale.detail.weight(.medium)).lineLimit(1).gridColumnAlignment(
                            .leading)
                        Text(item.text).font(TypeScale.detail.bold().monospacedDigit())
                            .gridColumnAlignment(.trailing)
                        bar(item)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, side)
        }
    }

    private func bar(_ item: Item) -> some View {
        let part = Double(item.count) / Double(max(1, items.map(\.count).max() ?? 1))
        return GeometryReader { space in
            RoundedRectangle(cornerRadius: Radius.bar)
                .fill(isFault ? tone.critical : tone.outline)
                .frame(width: max(3, part * space.size.width))
        }
        .frame(height: isFault ? 18 : 10)
        .accessibilityHidden(true)
    }
}
