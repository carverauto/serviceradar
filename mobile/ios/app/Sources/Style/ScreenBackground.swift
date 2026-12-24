import ServiceRadarDesign
import SwiftUI

extension View {
    /// The canvas behind a list or a form, in place of the system's grey.
    func screenBackground() -> some View {
        scrollContentBackground(.hidden).background(Palette.canvas)
    }
}
