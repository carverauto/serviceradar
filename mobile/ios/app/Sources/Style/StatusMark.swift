import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// A status is its symbol and a word. The color only helps.
struct StatusMark: View {
    let severity: Severity
    /// Nil for the word of the status itself.
    var word: String?

    var body: some View {
        let status = severity.status
        HStack(spacing: Spacing.xsmall) {
            Image(systemName: status.symbol).accessibilityHidden(true)
            Text(word ?? status.word)
        }
        .font(TypeScale.label)
        .foregroundStyle(status.foreground)
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xsmall)
        .background(status.background, in: RoundedRectangle(cornerRadius: Radius.small))
    }
}

extension Severity {
    var color: Color { status.foreground }

    fileprivate var status: Status {
        switch self {
        case .ok: .ok
        case .warning: .warning
        case .critical: .critical
        case .unknown: .unknown
        }
    }
}
