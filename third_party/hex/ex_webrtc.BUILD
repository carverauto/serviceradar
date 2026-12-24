load("@rules_elixir//:mix_app.bzl", "mix_app")
load("@serviceradar//build:hex_compile_env.bzl", "HEX_COMPILE_ENV_CONFIG")

package(default_visibility = ["//visibility:public"])

# Hand-written: ex_webrtc is pinned from git rather than Hex (see
# //third_party/hex:extensions.bzl), so //third_party/hex:stubs does not emit it and must not
# prune it. Deps mirror its own mix.exs, without the optional ex_sctp. Compiled with Mix, like
# the generated stubs, so mix.exs and Mix.Project introspection work.
filegroup(
    name = "sources",
    srcs = glob(
        ["**/*"],
        allow_empty = True,
    ),
)

mix_app(
    name = "erlang_app",
    srcs = [":sources"],
    hdrs = glob(
        ["include/**/*.hrl"],
        allow_empty = True,
    ),
    app_name = "ex_webrtc",
    extra_config = HEX_COMPILE_ENV_CONFIG,
    deps = [
        "@hex_crc//:erlang_app",
        "@hex_ex_dtls//:erlang_app",
        "@hex_ex_ice//:erlang_app",
        "@hex_ex_libsrtp//:erlang_app",
        "@hex_ex_rtcp//:erlang_app",
        "@hex_ex_rtp//:erlang_app",
        "@hex_ex_sdp//:erlang_app",
        "@rules_elixir//elixir",
    ],
)
