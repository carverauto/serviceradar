import Foundation
import ServiceRadarPlaylist
import Testing

struct SameServerTests {
    let address = URL(string: "https://host01.example.com/api/cameras/1/playlist.m3u8?media_token=t")!

    @Test func thePlaylistOfAnInstallationIsPlayed() {
        let playlist = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-MAP:URI="blocks/1/init?source=auto&media_token=t"
            #EXTINF:2.000,
            blocks/1/fragments/0?source=auto&media_token=t
            #EXTINF:2.000,
            https://HOST01.example.com:443/api/cameras/1/blocks/1/fragments/1
            #EXT-X-ENDLIST
            """
        #expect(staysOnServer(playlist: playlist, from: address))
    }

    @Test(arguments: [
        "https://host02.example.com/fragment",
        "//host02.example.com/fragment",
        "http://host01.example.com/fragment",
        "https://host01.example.com:8443/fragment",
        "https://host01.example.com@host02.example.com/fragment",
        "file:///private/fragment",
        "#EXT-X-MAP:URI=\"https://host02.example.com/init\"",
        "#EXT-X-KEY:METHOD=AES-128,URI=\"https://host02.example.com/key\",IV=0x1",
        "\thttps://host02.example.com/fragment",
    ])
    func noOtherServerIsAsked(line: String) {
        #expect(!staysOnServer(playlist: "#EXTM3U\r\nblocks/1/fragments/0\r\n\(line)\r\n", from: address))
    }
}
