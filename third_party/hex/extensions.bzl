"""The Hex closure, as a single module extension.

This is the whole Hex section of the root MODULE.bazel:

    hex_ext = use_extension("//third_party/hex:extensions.bzl", "hex")
    use_repo(hex_ext, "hexpm")

It used to be ~2,200 lines of `hex_archive()` calls, pasted in by hand from a file the
generator wrote. The data now lives in `hex_packages.bzl` next to the BUILD stubs it
describes, and the same generator run produces both, so the two cannot disagree.

Depend on a package as `@hexpm//:<app>` -- for example `@hexpm//:ecto`. There is exactly one
label per package, because a Bazel repository name is global. If a future closure genuinely
needs two versions of one package side by side, the convention is a version-suffixed pair
(`@hexpm//:plug_crypto_2_1`, `@hexpm//:plug_crypto_2_2`) with each target choosing; until
then the generator consolidates disagreeing locks onto the highest version.

The hub is `@hexpm`, not `@hex`: `@hex` is already the Hex package manager itself, built as
a Mix archive in MODULE.bazel so that Mix can resolve an SCM for dev-only deps.
"""

load("@rules_erlang//bzlmod:hex_packages.bzl", "git_pkg", "hex_packages_extension", "hex_pkg")
load(":hex_packages.bzl", "HEX_PACKAGES")

# Label() rather than a bare string: this is resolved against the repository holding the
# .bzl file that writes it, and the factory it is handed to lives in @rules_erlang.
def _stub(app):
    return Label("//third_party/hex:" + app + ".BUILD")

# Source patches for packages in the generated hex_packages.bzl, by application name.
_HEX_PATCHES = {
    # Let a client or bidirectional stream outlive max_body_size. See the patch header.
    "grpc_server": [Label("//third_party/patches/grpc_server:stream_lifetime_limit.patch")],
}

def _hex_package(app, hex_name, version, sha256):
    return hex_pkg(
        name = app,
        package_name = hex_name,
        version = version,
        sha256 = sha256,
        build_file = _stub(app),
        patches = _HEX_PATCHES.get(app),
        patch_args = ["-p1"],
    )

hex = hex_packages_extension(
    packages = [
        _hex_package(app, hex_name, version, sha256)
        for (app, hex_name, version, sha256) in HEX_PACKAGES
    ] + [
        # bundlex is not a Hex package -- serviceradar_core_elx pins it
        # from git (membraneframework/bundlex v1.5.4). It ships a Mix compiler that
        # bunch_native and the rest of the Membrane stack invoke as `compile.bundlex`, so
        # without it those packages fail with `The task "compile.bundlex" could not be found`.
        #
        # It belongs in this extension rather than in MODULE.bazel so that it lands in the
        # same repo-mapping namespace as the fetched packages: that is what lets a generated
        # stub inside @hex_bunch_native refer to @hex_bundlex//:erlang_app directly.
        git_pkg(
            name = "bundlex",
            remote = "https://github.com/membraneframework/bundlex.git",
            commit = "8f3b94a8d643c4513d61355be53136cb2ea8fbb4",
            build_file = _stub("bundlex"),
            # Resolve precompiled OS deps from BUNDLEX_LOCAL_PRECOMPILED_DIR before reaching
            # for github.com. Without it `mix deps.compile` downloads ffmpeg and friends
            # inside a build action -- unkeyed, and once per consuming plugin. See the patch
            # header.
            patches = [
                Label("//third_party/patches/bundlex:local_precompiled.patch"),
                # Build natives with the hermetic $CC/$CXX //build:mix_app.bzl exports
                # instead of the executor image's gcc. See the patch header for why this
                # patches the GCC toolchain rather than selecting Toolchain.Custom.
                Label("//third_party/patches/bundlex:hermetic_cc.patch"),
                # Pick the precompiled OS-dep URL from the TARGET triple that
                # //build:mix_app.bzl exports, not from the executor's BEAM. Without it an
                # arm64 build asks for `<dep>_linux_x86.tar.gz`, misses the staged arm
                # archive (matching is by basename) and downloads an x86 library.
                Label("//third_party/patches/bundlex:target_triple.patch"),
            ],
            patch_args = ["-p1"],
        ),
        # Pinned from git for the same reason as bundlex: serviceradar_core_elx overrides
        # it in mix.exs. ex_turn 0.2.3 drops TURN ChannelData that a server pads to four
        # bytes, which loses the tail of a browser's DTLS ClientHello on a relayed WebRTC
        # pair; gives two in-flight ChannelBinds the same channel number; and fails the
        # whole allocation when the server refuses one peer. carverauto/ex_turn carries
        # the fixes proposed upstream as elixir-webrtc/ex_turn#12, #13 and #15. Drop this
        # once a Hex release includes them.
        git_pkg(
            name = "ex_turn",
            remote = "https://github.com/carverauto/ex_turn.git",
            commit = "d1a3134180f97a9efe029071514721e530702eb4",
            build_file = _stub("ex_turn"),
        ),
        # Pinned from git for the same reason: serviceradar_core_elx overrides it in mix.exs.
        # ex_webrtc 0.15.1 keeps 200 packets for retransmission, a tenth of a second of a
        # 20 Mbit/s camera. carverauto/ex_webrtc is 0.15.1 with about one second, and
        # retransmissions no longer push originals out of the history.
        git_pkg(
            name = "ex_webrtc",
            remote = "https://github.com/carverauto/ex_webrtc.git",
            commit = "a98a07eb0642a9a6b00043888e85b8c0fa9e6445",
            build_file = _stub("ex_webrtc"),
        ),
    ],
)
