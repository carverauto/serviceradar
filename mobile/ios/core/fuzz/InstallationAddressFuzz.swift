import ServiceRadarCore

/// Any accepted input must be HTTPS and must parse back to itself.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzInstallationAddress(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    let input = String(decoding: UnsafeBufferPointer(start: data, count: size), as: UTF8.self)
    guard let address = try? InstallationAddress(input) else { return 0 }
    precondition(address.origin.hasPrefix("https://"))
    precondition((try? InstallationAddress(address.origin)) == address)
    return 0
}
