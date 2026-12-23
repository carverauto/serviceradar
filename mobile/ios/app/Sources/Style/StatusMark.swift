import ServiceRadarDashboards
import ServiceRadarDesign
import SwiftUI

/// A status is its symbol and a word. The color only helps. What is as it should be is quiet.
struct StatusMark: View {
    let severity: Severity
    /// Nil for the word of the status itself.
    var word: String?

    var body: some View {
        let status = severity.status
        HStack(spacing: Spacing.xsmall) {
            if severity != .ok { Image(systemName: status.symbol).accessibilityHidden(true) }
            Text(word ?? status.word)
        }
        .font(severity == .ok ? TypeScale.detail : TypeScale.label)
        .foregroundStyle(severity == .ok ? Palette.muted : status.foreground)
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
