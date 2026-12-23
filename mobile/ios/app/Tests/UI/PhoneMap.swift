import XCTest

/// A map is one picture for a screen reader, so the tests look at its colors.
extension Phone {
    /// What a tile, a point or a cluster is drawn in, as in `design/tokens.json`.
    enum MapColor {
        case ok, critical
    }

    /// Opens a dashboard from the catalog. Its map has a point of this color in the middle.
    func openMap(_ dashboard: String, withPoint color: MapColor) -> XCUIElement {
        openCatalog()
        scroll(to: element(dashboard)).tap()
        // With large text it starts below the screen, where the page has not made it yet.
        let map = scroll(to: labelled("Map. "))
        // A slow simulator scrolls further than the finger moves.
        for _ in 0..<20 {
            let middle = map.frame.midY / app.frame.height
            if middle > 0.6 { swipe(from: 0.6, to: 0.45) } else if middle < 0.3 { swipe(from: 0.45, to: 0.6) }
        }
        waitUntil("the map is drawn") { shows(color, inMiddleOf: map) }
        return map
    }

    /// Whether some pixel in the middle of the element has the color.
    func shows(_ color: MapColor, inMiddleOf element: XCUIElement) -> Bool {
        let wanted: [Int] =
            switch (color, look) {
            case (.ok, .dark): [0x5a, 0xd6, 0x9b]
            case (.ok, _): [0x08, 0x68, 0x3f]
            case (.critical, .dark): [0xff, 0x8f, 0x8c]
            case (.critical, _): [0xb4, 0x23, 0x2f]
            }
        return hasPixel(inMiddleOf: element) { pixel in
            zip(pixel, wanted).allSatisfy { abs($0 - $1) < 12 }
        }
    }

    /// Whether this is true for some pixel, given as red, green and blue.
    func hasPixel(inMiddleOf element: XCUIElement, where isIt: ([Int]) -> Bool) -> Bool {
        guard element.exists, let image = element.screenshot().image.cgImage else { return false }
        let side = image.width / 10
        let middle = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        guard let part = image.cropping(to: middle), let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 4 * side, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.draw(part, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = context.data?.bindMemory(to: UInt8.self, capacity: 4 * side * side) else { return false }
        return (0..<side * side).contains { pixel in
            isIt((0..<3).map { Int(pixels[4 * pixel + $0]) })
        }
    }
}
