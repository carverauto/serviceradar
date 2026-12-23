import ServiceRadarDesign
import SwiftUI

/// The colours on a ground. All drawings and buttons take them from here, so that each can stand on the canvas and
/// on a red or green field.
public struct Tone: Sendable {
    public let ink: Color
    public let muted: Color
    /// Thin lines of charts.
    public let outline: Color
    /// Hairlines between rows.
    public let line: Color
    /// Second buttons.
    public let selected: Color
    /// Blocks and marks of devices that do not answer.
    public let critical: Color
    public let warning: Color
    /// Words of a fault.
    public let criticalText: Color
    /// The button that answers an alert.
    public let answer: Color
    public let onAnswer: Color
    public let main: Color
    public let onMain: Color
    public let link: Color

    public static let canvas = Tone(
        ink: Palette.ink, muted: Palette.muted, outline: Palette.outline, line: Palette.line,
        selected: Palette.selected, critical: Status.critical.fill, warning: Status.warning.fill,
        criticalText: Status.critical.foreground, answer: Palette.ink, onAnswer: Palette.canvas,
        main: Palette.brandFill, onMain: Palette.onBrand, link: Palette.brand)
    public static let critical = field(onButton: Palette.Field.onCriticalButton)
    public static let calm = field(onButton: Palette.Field.onCalmButton)

    private static func field(onButton: Color) -> Tone {
        let ink = Palette.Field.ink
        return Tone(
            ink: ink, muted: Palette.Field.muted, outline: Palette.Field.outline, line: Palette.Field.line,
            selected: Palette.Field.selected, critical: ink, warning: ink, criticalText: ink, answer: ink,
            onAnswer: onButton, main: ink, onMain: onButton, link: ink)
    }
}

extension EnvironmentValues {
    @Entry public var tone = Tone.canvas
    /// The space at the sides of a page. Drawings run to its edge, words do not.
    @Entry public var pageSide = Spacing.side
    /// The first field of a page goes on behind the bar above it. Not where the page has a line of its own there.
    @Entry public var isFieldBehindBar = true
}
