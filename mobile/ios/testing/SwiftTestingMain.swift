import Testing

/// The entry point SwiftPM generates for a Swift Testing bundle.
@main struct SwiftTestingMain {
    static func main() async {
        await Testing.__swiftPMEntryPoint() as Never
    }
}
