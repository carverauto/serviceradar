"""Render production view code (HEEx or JSON) with declared synthetic input, without starting the app."""

load("@rules_elixir//private:elixir_toolchain.bzl", "elixir_dirs", "erlang_dirs", "erlang_preamble")
load("@rules_erlang//:erlang_app_info.bzl", "ErlangAppInfo", "flat_deps")
load("@rules_erlang//private:util.bzl", "erl_libs_contents")

def _impl(ctx):
    libs_name = ctx.label.name + "_deps"
    libs = erl_libs_contents(ctx, deps = flat_deps([ctx.attr.app]), headers = False, dir = libs_name)
    (_, release, erlang_files) = erlang_dirs(ctx)
    (elixir_home, elixir_files) = elixir_dirs(ctx)
    outputs = ctx.outputs.outs or [ctx.actions.declare_file(ctx.label.name + ".html")]
    ctx.actions.run_shell(
        inputs = depset(
            [ctx.file.renderer] + libs + ([release] if release else []),
            transitive = [erlang_files.files, elixir_files.files],
        ),
        outputs = outputs,
        env = {"ELIXIR_ERL_OPTIONS": "+fnu"},
        command = erlang_preamble(ctx) + """
export PATH="$ABS_ERLANG_HOME/bin:$PWD/{elixir}/bin:$PATH"
export ERL_LIBS="$PWD/{libs}"
"{elixir}/bin/elixir" "$@"
""".format(elixir = elixir_home, libs = ctx.bin_dir.path + "/" + ctx.label.package + "/" + libs_name),
        arguments = [ctx.file.renderer.path] + [output.path for output in outputs],
        mnemonic = "WebNgViewFixture",
        progress_message = "Rendering %{label} from production view code with invented input",
    )
    return [DefaultInfo(files = depset(outputs))]

component_browser_fixture = rule(
    implementation = _impl,
    attrs = {
        "app": attr.label(mandatory = True, providers = [ErlangAppInfo]),
        "outs": attr.output_list(doc = "Files the renderer writes, passed to it in this order. Default: <name>.html."),
        "renderer": attr.label(mandatory = True, allow_single_file = [".exs"]),
    },
    toolchains = ["@rules_elixir//:toolchain_type"],
)
