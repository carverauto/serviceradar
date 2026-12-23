import CoreText
import SwiftUI
import UIKit

/// The type of headings and large figures: SF Pro in bold and narrow. It grows with the text size of the user.
public struct NarrowStyle: Equatable, Sendable {
    let size: CGFloat
    let line: CGFloat
    /// Percent of the usual width.
    let width: Int
    let relativeTo: Font.TextStyle

    fileprivate func font(size: CGFloat) -> Font { Font(uiFont(size: size)) }

    /// For the titles that the system draws.
    public var titleFont: UIFont { uiFont(size: size) }

    private func uiFont(size: CGFloat) -> UIFont {
        let usual = UIFont.systemFont(ofSize: size, weight: .bold)
        // The width axis of SF Pro. A font without it keeps its usual width.
        let axis = [NSNumber(value: 0x7764_7468): NSNumber(value: width)]
        let name = UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)
        return UIFont(descriptor: usual.fontDescriptor.addingAttributes([name: axis]), size: size)
    }
}

extension View {
    /// Use it in place of `font` for a heading or a large figure.
    public func narrow(_ style: NarrowStyle) -> some View { modifier(NarrowText(style: style)) }
}

private struct NarrowText: ViewModifier {
    let style: NarrowStyle
    @ScaledMetric private var size: CGFloat

    init(style: NarrowStyle) {
        self.style = style
        _size = ScaledMetric(wrappedValue: style.size, relativeTo: style.relativeTo)
    }

    func body(content: Content) -> some View {
        let text = content.font(style.font(size: size).monospacedDigit()).tracking(-0.012 * size)
        if #available(iOS 26, *) {
            text.lineHeight(.exact(points: size * style.line / style.size)).textRenderer(WholeLetters(size: size))
        } else {
            // The system gives no smaller line before iOS 26.
            text.font(style.font(size: size).monospacedDigit().leading(.tight))
        }
    }
}

/// iOS 26 cuts off what is outside the lines, and in lines this small that is the lower end of a "g".
@available(iOS 18, *)
private struct WholeLetters: TextRenderer {
    let size: CGFloat

    var displayPadding: EdgeInsets { EdgeInsets(top: size * 0.3, leading: 0, bottom: size * 0.3, trailing: 0) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout { context.draw(line) }
    }
}
