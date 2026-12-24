"""The font, the country outline and the licence texts that both apps bundle for maps.

Each file comes from a fixed revision of the project that publishes it and is checked
against its hash.
"""

_FONTS = "https://raw.githubusercontent.com/protomaps/basemaps-assets/028c18f713baecad011301ff7a69acc39bcc2ae7/fonts/"
_NATURAL_EARTH = "https://raw.githubusercontent.com/nvkelso/natural-earth-vector/f1890d9f152c896d250a77557a5751a93d494776/"
_MAPLIBRE = "https://raw.githubusercontent.com/maplibre/maplibre-native/"

# Unicode ranges of Noto Sans Regular: Latin, Latin Extended, Greek, Cyrillic, punctuation.
GLYPH_RANGES = {
    "0-255": "62c6d49b15fa836eb6aa45e259c7ca6762f44b011b09e47776efbe4a6db1b397",
    "256-511": "2eca7561f9f566bcacfda5dd04fb5880baec1328ec0f5484678289a13994de8a",
    "768-1023": "537ccbee79180f4f8b3f6d2bdd27df979260ce1a0358c40d7aa7db505d9b03aa",
    "1024-1279": "302231023f7048d9694a7b3f3b737c8bc378f5af0175aed5bb4f2f3b6188919a",
    "8192-8447": "8ea977a587352fe31b4159ffdbc9a40be79056f2472017c742ea1e4a931864b9",
}

_FILES = {
    "countries.geojson": (
        _NATURAL_EARTH + "geojson/ne_110m_admin_0_countries.geojson",
        "6866c877d39cba9c357620878839b336d569f8c662d3cfab4cb1dbe2d39c977f",
    ),
    "licenses/natural-earth.md": (
        _NATURAL_EARTH + "LICENSE.md",
        "2631b5b39b6d1acc56de75235109b5af2dbb4b0ac5a127b6f06185977247fd4b",
    ),
    "licenses/noto-sans.txt": (
        _FONTS + "OFL.txt",
        "7713cfc8e3c36d5ec4aa3d6cffe7500a1b3310f8a86d914b8ea09c2a9dee7c2d",
    ),
    "licenses/maplibre-android.md": (
        _MAPLIBRE + "android-v13.8.0/platform/android/LICENSE.md",
        "db3cc41e2c79f394a1dddd890c55c263426175029a898d5167820498ddebf152",
    ),
    "licenses/maplibre-ios.md": (
        _MAPLIBRE + "ios-v7.1.0/platform/ios/LICENSE.md",
        "88adc1c42d7b0656580d8f42d81fc0f6ec1ab12417b68c7d3a20598d9bbcea19",
    ),
} | {
    "glyphs/{}.pbf".format(range): (
        _FONTS + "Noto%20Sans%20Regular/{}.pbf".format(range),
        sha256,
    )
    for range, sha256 in GLYPH_RANGES.items()
}

def _map_downloads_impl(repository_ctx):
    for name, (url, sha256) in _FILES.items():
        repository_ctx.download(url, output = name, sha256 = sha256)
    repository_ctx.file("BUILD.bazel", "exports_files({})\n".format(repr(_FILES.keys())))

map_downloads = repository_rule(implementation = _map_downloads_impl)
