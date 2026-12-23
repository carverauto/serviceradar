import ImageIO
import ServiceRadarCameras
import ServiceRadarDesign
import SwiftUI
import UIKit

enum PictureShape {
    /// The usual one of a camera. A picture of another shape is fitted into it.
    static let ratio: CGFloat = 16.0 / 9
}

/// The place of a picture, as wide as there is room. It grows when large text in it needs more height.
struct PicturePlace<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            Color.clear.aspectRatio(PictureShape.ratio, contentMode: .fit)
            content()
        }
        .frame(maxWidth: .infinity)
        .background(Palette.subtle)
    }
}

/// A sentence in the place of a picture.
struct PictureText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(TypeScale.caption)
            .foregroundStyle(Palette.muted)
            .multilineTextAlignment(.center)
            // Where the place has a fixed height, the largest text may need more.
            .minimumScaleFactor(0.5)
            .padding(Spacing.small)
    }
}

/// The still of a camera, or why there is none. Nil stands for one that is on its way.
struct StillPicture: View {
    let still: CameraStill?
    /// What a screen reader says for the picture. Nil when something else says it.
    var label: String?
    var isFilling = false

    var body: some View {
        switch still {
        case .picture(let file, _): JPEGPicture(file: file, label: label, isFilling: isFilling)
        case .missing(let reason): PictureText(text: reason)
        case nil:
            Image(systemName: "video")
                .font(TypeScale.title)
                .foregroundStyle(Palette.muted)
                .accessibilityHidden(true)
        }
    }
}

/// A JPEG file, decoded no larger than it is shown, because a list holds many of them.
struct JPEGPicture: View {
    private struct Wanted: Equatable {
        let file: Data
        let pixels: Int
    }

    let file: Data
    var label: String?
    /// Fills its place and cuts off what is over the edge.
    var isFilling = false
    @State private var picture: UIImage?
    @State private var width: CGFloat = 0
    @Environment(\.displayScale) private var scale

    var body: some View {
        let wanted = Wanted(file: file, pixels: Int(width * scale))
        Color.clear
            .aspectRatio(PictureShape.ratio, contentMode: .fit)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                width = $0
            }
            .overlay {
                if let picture {
                    Image(uiImage: picture).resizable().aspectRatio(contentMode: isFilling ? .fill : .fit)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label ?? ""))
            .accessibilityAddTraits(.isImage)
            .accessibilityHidden(label == nil)
            .task(id: wanted) {
                guard wanted.pixels > 0 else { return }
                let decoded = await decode(wanted.file, pixels: wanted.pixels)
                if !Task.isCancelled { picture = decoded }
            }
    }
}

/// Not on the main thread. Nil when the file is no picture.
private func decode(_ file: Data, pixels: Int) async -> UIImage? {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels,
    ]
    guard let source = CGImageSourceCreateWithData(file as CFData, nil),
        let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { return nil }
    return UIImage(cgImage: picture)
}

/// Says when stills were taken, in the time and the words of the user's place.
struct StillCaptions: DynamicProperty {
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale

    /// Nil without a picture.
    func caption(of still: CameraStill?) -> String? {
        still?.caption(now: Date(), timeZone: timeZone, locale: locale)
    }
}

struct StillCaption: View {
    let text: String

    var body: some View { Text(text).font(TypeScale.caption).foregroundStyle(Palette.muted) }
}
