"""Fetch pinned Debian 13 (Trixie) runtime debs for distroless Elixir images."""

load(":packages.bzl", "ELIXIR_BASE_PACKAGES", "GIT_RUNTIME_PACKAGES", "SNAPSHOT_TIMESTAMP")

_PACKAGE_SETS = {
    "elixir_base": ELIXIR_BASE_PACKAGES,
    "git_runtime": GIT_RUNTIME_PACKAGES,
}

def _debian_runtime_repository_impl(repository_ctx):
    arch = repository_ctx.attr.arch
    package_set = repository_ctx.attr.package_set
    for path, sha256 in _PACKAGE_SETS[package_set][arch]:
        repository_ctx.download(
            url = [
                "https://snapshot.debian.org/archive/debian/" + SNAPSHOT_TIMESTAMP + "/" + path,
                "https://deb.debian.org/debian/" + path,
            ],
            output = path.split("/")[-1],
            sha256 = sha256,
        )
    repository_ctx.file("BUILD.bazel", """
package(default_visibility = ["//visibility:public"])
filegroup(name = "packages", srcs = glob(["*.deb"]))
""")

_debian_runtime_repository = repository_rule(
    implementation = _debian_runtime_repository_impl,
    attrs = {
        "arch": attr.string(mandatory = True, values = ["amd64", "arm64"]),
        "package_set": attr.string(mandatory = True, values = ["elixir_base", "git_runtime"]),
    },
)

def _debian_elixir_runtime_impl(_module_ctx):
    for arch in ["amd64", "arm64"]:
        _debian_runtime_repository(
            name = "debian_elixir_runtime_" + arch,
            arch = arch,
            package_set = "elixir_base",
        )
        _debian_runtime_repository(
            name = "debian_git_runtime_" + arch,
            arch = arch,
            package_set = "git_runtime",
        )

debian_elixir_runtime = module_extension(implementation = _debian_elixir_runtime_impl)
