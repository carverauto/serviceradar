import ServiceRadarDesign
import SwiftUI

/// One of a few parts of a page. In the largest text sizes the choices stand below each other.
struct SegmentChoice<Segment: Hashable>: View {
    let name: String
    let segments: [(value: Segment, title: String)]
    @Binding var chosen: Segment
    @Environment(\.dynamicTypeSize) private var textSize

    /// `name` is for VoiceOver.
    init(_ name: String, _ segments: [(value: Segment, title: String)], chosen: Binding<Segment>) {
        self.name = name
        self.segments = segments
        _chosen = chosen
    }

    var body: some View {
        if textSize.isAccessibilitySize {
            VStack(spacing: 2) {
                ForEach(segments, id: \.value) { segment in
                    Button {
                        chosen = segment.value
                    } label: {
                        HStack {
                            Text(segment.title).font(TypeScale.button)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if segment.value == chosen { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }
                        .padding(12)
                        .background(
                            segment.value == chosen ? Palette.segment : .clear, in: .rect(cornerRadius: 14)
                        )
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(segment.value == chosen ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Palette.selected, in: .rect(cornerRadius: Radius.control))
        } else {
            Picker(name, selection: $chosen) {
                ForEach(segments, id: \.value) { Text($0.title).tag($0.value) }
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
        }
    }
}
