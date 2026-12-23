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

mobile_contracts = repository_rule(implementation = _mobile_contracts_impl)
