import Foundation

@testable import ServiceRadarCameras

/// Whatever the server sends to open a live camera, WebRTC gets only addresses that it can read.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzSignalling(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    let input = Data(UnsafeBufferPointer(start: data, count: size))
    _ = try? Relay(document: input)
    _ = try? LiveBudget(document: input)
    if let remote = try? RemoteCandidates(document: input) {
        precondition(remote.candidates.allSatisfy { !$0.candidate.isEmpty })
    }
    if let viewer = try? Viewer(document: input) {
        for server in viewer.iceServers {
            precondition(!server.urls.isEmpty)
            for url in server.urls {
                precondition(["stun", "stuns", "turn", "turns"].contains(url.prefix { $0 != ":" }))
                precondition(!url.contains(where: \.isWhitespace))
            }
        }
    }
    return 0
}
