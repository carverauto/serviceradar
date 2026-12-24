"""The files of contracts/mobile, which this module shares with the server, as one repository.

They lie outside this module, in the root of the Git repository. Bazel watches each
directory this reads and fetches the repository again when a file is added or removed.
"""

def _mobile_contracts_impl(repository_ctx):
    root = repository_ctx.workspace_root.dirname.get_child("contracts", "mobile")
    for directory, prefix in [(root, ""), (root.get_child("scenarios"), "scenarios/")]:
        for entry in directory.readdir():
            if entry.basename.endswith(".json"):
                repository_ctx.symlink(entry, prefix + entry.basename)
    for entry in root.get_child("arrow").readdir():
        if entry.basename.endswith((".arrow", ".json")):
            repository_ctx.symlink(entry, "arrow/" + entry.basename)

    repository_ctx.file("BUILD.bazel", """\
exports_files(
    ["BUILD.bazel"] + glob(["**/*.json"]),
    visibility = ["//visibility:public"],
)

filegroup(
    name = "files",
    srcs = glob(["**/*.json"]),
    visibility = ["//visibility:public"],
)
""")

    # Arrow files written by the server's encoder, each with a JSON file that says what is in
    # it. Tests find the other files next to this BUILD file.
    repository_ctx.file("arrow/BUILD.bazel", """\
exports_files(["BUILD.bazel"])

filegroup(
    name = "files",
    srcs = glob(["*.arrow", "*.json"]),
    visibility = ["//visibility:public"],
)

filegroup(
    name = "arrow",
    srcs = glob(["*.arrow"]),
    visibility = ["//visibility:public"],
)
""")

mobile_contracts = repository_rule(implementation = _mobile_contracts_impl)
