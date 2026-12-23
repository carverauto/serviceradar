import Foundation

/// Whether every address in the text of an HLS playlist is on the server that the playlist came from. The player
/// itself would load from any server.
public func staysOnServer(playlist text: String, from address: URL) -> Bool {
    addresses(in: text).allSatisfy { written in
        guard let absolute = URL(string: written, relativeTo: address) else { return false }
        return server(of: absolute) == server(of: address)
    }
}

/// The lines without a "#", and the URI attributes of the tags.
private func addresses(in text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
        guard line.hasPrefix("#") else { return [line.trimmingCharacters(in: .whitespaces)] }
        return line.matches(of: /URI="([^"]*)"/).map { String($0.output.1) }
    }
}

private struct Server: Equatable {
    let scheme: String?
    let host: String?
    let port: Int?
}

private func server(of address: URL) -> Server {
    let scheme = address.scheme?.lowercased()
    return Server(
        scheme: scheme, host: address.host()?.lowercased(), port: address.port ?? (scheme == "https" ? 443 : nil))
}
