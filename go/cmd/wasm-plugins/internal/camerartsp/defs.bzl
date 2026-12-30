"""Common inputs for the independently vendored camera plugins."""

load("@io_bazel_rules_go//go:def.bzl", "go_library")

def camera_plugin_sources():
    """Build TinyGo and native tests against the same receiver and plugin SDK."""
    native.filegroup(
        name = "srcs",
        srcs = native.glob(["**"], exclude = ["dist/**"]) + [
            "//go/cmd/wasm-plugins/internal/camerartsp:srcs",
        ],
    )
    go_library(
        name = "inventory_sdk",
        testonly = True,
        srcs = native.glob(["vendor/github.com/carverauto/serviceradar-sdk-go/v2/sdk/*.go"]),
        importpath = "github.com/carverauto/serviceradar-sdk-go/v2/sdk",
        visibility = ["//visibility:private"],
    )
    go_library(
        name = "camera_rtsp",
        testonly = True,
        srcs = ["//go/cmd/wasm-plugins/internal/camerartsp:go_sources"],
        importpath = "github.com/carverauto/serviceradar/contrib/plugins/go/internal/camerartsp",
        visibility = ["//visibility:private"],
        deps = [":inventory_sdk"],
    )
