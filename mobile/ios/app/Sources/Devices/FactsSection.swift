import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// What a device or a port says about itself.
struct FactsSection: View {
    let fields: [RowView.Field]
    /// As many letters without a space have room in half of the page.
    private static let mostLetters = 17

    @Environment(\.dynamicTypeSize) private var textSize

    private func isLong(_ field: RowView.Field) -> Bool {
        field.value.split(separator: " ").contains { $0.count > Self.mostLetters }
    }

    /// Two short ones share a line. A long one has its own, because no name breaks in its middle.
    private var lines: [[RowView.Field]] {
        guard !textSize.isAccessibilitySize else { return fields.map { [$0] } }
        return fields.reduce(into: []) { lines, field in
            if let last = lines.last, last.count == 1, !isLong(last[0]), !isLong(field) {
                lines[lines.count - 1].append(field)
            } else {
                lines.append([field])
            }
        }
    }

    var body: some View {
        SectionHeader("Facts") {
            CopyFactsButton(fields: fields).labelStyle(.titleOnly)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
        }
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: Spacing.medium) {
                    ForEach(line, id: \.label) { FieldRow(field: $0).frame(maxWidth: .infinity, alignment: .leading) }
                    if line.count == 1, !textSize.isAccessibilitySize, !isLong(line[0]) {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                    }
                }
            }
        }
        .pageSidePadding()
        .padding(.top, 2)
    }
}

struct CopyFactsButton: View {
    let fields: [RowView.Field]
    @State private var copies = 0

    var body: some View {
        Button(copies == 0 ? "Copy all" : "Copied", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = fields.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
            copies += 1
        }
        .sensoryFeedback(.success, trigger: copies)
        .task(id: copies) {
            guard copies > 0 else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copies = 0
        }
    }
}
