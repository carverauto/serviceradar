import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// A port with what it carries, or why it carries nothing. A tap opens its page.
struct PortRow: View {
    let port: DevicePort
    /// For a list in which the user looks for one.
    var showsNumber = false
    /// For a list where the ports have several states and no title says which.
    var namesState = false
    let open: () -> Void
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Button(action: open) {
            let layout =
                textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if showsNumber, !textSize.isAccessibilitySize {
                    Text(port.number).font(TypeScale.label.monospacedDigit()).frame(width: 30, alignment: .leading)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    NameText(port.name).font(TypeScale.label)
                    if let detail = port.detail(namesState: namesState) {
                        Text(detail).font(TypeScale.caption).foregroundStyle(Palette.muted).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                end
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(Palette.ink)
            .padding(.vertical, 7)
            .padding(.horizontal, side)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var end: some View {
        switch port.standing {
        case .up, .errors:
            if port.standing == .errors {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Status.warning.fill)
                    .accessibilityLabel("Errors").accessibilityHidden(namesState)
            }
            if let load = port.load { LoadBar(load).frame(width: 96) }
            if let value = port.value {
                Text(value).font(TypeScale.label.monospacedDigit()).lineLimit(1).fixedSize()
                    .frame(minWidth: port.load == nil ? 0 : 68, alignment: .trailing)
            } else if port.standing == .up {
                word("Up", "checkmark.circle", Palette.muted)
            }
        case .down: word("Down", "xmark.circle.fill", Status.critical.foreground)
        case .noLink, .off, .unknown:
            if !namesState {
                Text(port.standing.rawValue).font(TypeScale.detail).foregroundStyle(Palette.muted)
            }
        }
    }

    /// The line below the name can have the word already.
    @ViewBuilder private func word(_ word: String, _ symbol: String, _ color: Color) -> some View {
        if namesState {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
        } else {
            Label(word, systemImage: symbol).font(TypeScale.label).foregroundStyle(color)
        }
    }
}

extension DevicePort {
    /// The number at the end of its name, as it is on the front of the device. Empty for one that is not there.
    var number: String {
        guard isPhysical else { return "" }
        let digits = name.reversed().prefix { $0.isASCII && $0.isNumber }
        return digits.isEmpty || digits.count > 4 ? index.map(String.init) ?? "" : String(digits.reversed())
    }
}
