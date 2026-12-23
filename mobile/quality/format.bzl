"""swift-format and ktlint, run on the Linux executors for the check and for the fix."""

def _formatted_sources_impl(ctx):
    out = ctx.actions.declare_directory(ctx.label.name)
    ctx.actions.run_shell(
        inputs = ctx.files.srcs + ctx.files._swift_toolchain,
        tools = [ctx.attr._ktlint[DefaultInfo].files_to_run],
        outputs = [out],
        arguments = [
            ctx.attr.srcs.label.workspace_root,
            out.path,
            ctx.file._swift_format.path,
            ctx.executable._ktlint.path,
        ],
        command = """
set -eu
cp -RL "$1/." "$2"
chmod -R u+w "$2"
"$3" format --in-place --recursive "$2"
"$3" lint --strict --recursive "$2"
"$4" --format --relative "$2/**/*.kt"
""",
        mnemonic = "FormatMobileSources",
        progress_message = "Formatting the Swift and Kotlin sources",
    )
    return [DefaultInfo(files = depset([out]), runfiles = ctx.runfiles([out]))]

formatted_sources = rule(
    implementation = _formatted_sources_impl,
    attrs = {
        "srcs": attr.label(mandatory = True),
        "_ktlint": attr.label(
            default = "//quality:ktlint",
            cfg = "exec",
            executable = True,
        ),
        # Part of the pinned Swift toolchain, so its version always matches the compiler.
        "_swift_format": attr.label(
            default = "@swift_toolchain_ubuntu24.04//:usr/bin/swift-format",
            allow_single_file = True,
        ),
        "_swift_toolchain": attr.label(default = "@swift_toolchain_ubuntu24.04//:swift_sdk_compiler_inputs"),
    },
)

def _format_impl(ctx):
    formatted = ctx.file.formatted
    launcher = ctx.actions.declare_file(ctx.label.name)

    # `bazel run` starts this on the caller's machine, so it only copies.
    ctx.actions.write(
        launcher,
        '#!/bin/sh\nexec cp -R "{}/." "$BUILD_WORKSPACE_DIRECTORY/"\n'.format(formatted.short_path),
        is_executable = True,
    )
    return [DefaultInfo(executable = launcher, runfiles = ctx.runfiles([formatted]))]

format = rule(
    implementation = _format_impl,
    attrs = {"formatted": attr.label(mandatory = True, allow_single_file = True)},
    executable = True,
)
