"""The hand-written Swift and Kotlin files of this module, as one repository.

A glob stops at package boundaries, so a check built on globs misses every package that
nobody listed. This walks the tree instead, and Bazel fetches the repository again when
something in the tree changes.
"""

_SUFFIXES = (".swift", ".kt")

# swift-format and ktlint look for these in the directories above each source.
_FORMAT_SETTINGS = [".editorconfig", ".swift-format"]

_MAX_DIRECTORIES = 100000

def _mobile_sources_impl(repository_ctx):
    root = repository_ctx.workspace_root

    # Not each directory by itself: Bazel fails when one that it watches is deleted.
    repository_ctx.watch_tree(root)
    prefix = len(str(root)) + 1
    pending = [root]
    for _ in range(_MAX_DIRECTORIES):
        if not pending:
            break
        for entry in pending.pop().readdir(watch = "no"):
            if entry.is_dir:
                if not entry.basename.startswith(("bazel-", ".")):
                    pending.append(entry)
            elif entry.basename.endswith(_SUFFIXES) or entry.basename in _FORMAT_SETTINGS:
                repository_ctx.symlink(entry, str(entry)[prefix:])
    if pending:
        fail("more than {} directories below {}".format(_MAX_DIRECTORIES, root))

    repository_ctx.file("BUILD.bazel", """\
exports_files(["BUILD.bazel"])

filegroup(
    name = "files",
    srcs = glob(
        ["**/*.swift", "**/*.kt", "**/.editorconfig", "**/.swift-format"],
        allow_empty = True,
    ),
    visibility = ["//visibility:public"],
)
""")

mobile_sources = repository_rule(implementation = _mobile_sources_impl)
