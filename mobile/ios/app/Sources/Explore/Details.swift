import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

struct FieldRows: View {
    let fields: [RowView.Field]

    var body: some View {
        ForEach(Array(fields.enumerated()), id: \.offset) { _, field in FieldRow(field: field) }
    }
}

/// A value with its name. It can be selected and copied.
struct FieldRow: View {
    let field: RowView.Field

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xsmall) {
            Text(field.label).font(TypeScale.caption).foregroundStyle(Palette.muted)
            Text(field.value).font(TypeScale.body).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}
