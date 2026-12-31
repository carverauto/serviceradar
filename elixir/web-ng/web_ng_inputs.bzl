"""Declare browser fixtures and the input files used by web-ng."""

load("@aspect_bazel_lib//lib:copy_to_bin.bzl", "copy_to_bin")
load("@aspect_bazel_lib//lib:write_source_files.bzl", "write_source_files")
load("@aspect_rules_js//js:defs.bzl", "js_library")
load(":component_fixture.bzl", "component_browser_fixture")
load(":world_fixture.bzl", "world_browser_fixture")

def web_ng_inputs():
    """Declare browser fixtures and the input files used by web-ng."""
    component_browser_fixture(
        name = "camera_import_browser_fixture",
        app = ":erlang_app",
        renderer = "test/fixtures/camera_import_component.exs",
    )

    component_browser_fixture(
        name = "camera_recordings_browser_fixture",
        app = ":erlang_app",
        renderer = "test/fixtures/camera_recordings_component.exs",
    )

    component_browser_fixture(
        name = "camera_timeline_workspace_browser_fixture",
        app = ":erlang_app",
        renderer = "test/fixtures/camera_timeline_workspace_component.exs",
    )

    write_source_files(
        name = "camera_recordings_browser_fixture_export",
        diff_test = False,
        files = {"camera_recordings_browser_fixture.html": ":camera_recordings_browser_fixture"},
        tags = ["manual"],
    )

    # The committed copies live in //contracts/mobile, whose diff tests keep them current.
    component_browser_fixture(
        name = "mobile_contract",
        outs = [
            "generated_mobile_contract/alert_acknowledged.json",
            "generated_mobile_contract/alert_already_acknowledged.json",
            "generated_mobile_contract/alert_snoozed.json",
            "generated_mobile_contract/bootstrap.json",
            "generated_mobile_contract/bootstrap_no_home_dashboard.json",
            "generated_mobile_contract/camera_playback.json",
            "generated_mobile_contract/camera_playlist.m3u8",
            "generated_mobile_contract/camera_relay_pending.json",
            "generated_mobile_contract/camera_relay_ready.json",
            "generated_mobile_contract/camera_snapshot_not_available.json",
            "generated_mobile_contract/camera_timeline.json",
            "generated_mobile_contract/camera_webrtc_session.json",
            "generated_mobile_contract/dashboard.json",
            "generated_mobile_contract/dashboard_package.json",
            "generated_mobile_contract/dashboards_folder.json",
            "generated_mobile_contract/dashboards_root.json",
            "generated_mobile_contract/dashboards_search.json",
            "generated_mobile_contract/discovery.json",
            "generated_mobile_contract/discovery_unavailable.json",
            "generated_mobile_contract/layer_sites.arrow",
            "generated_mobile_contract/panel_availability.json",
            "generated_mobile_contract/panel_categories.json",
            "generated_mobile_contract/panel_error.json",
            "generated_mobile_contract/panel_gauge.json",
            "generated_mobile_contract/panel_map.json",
            "generated_mobile_contract/panel_pivot.json",
            "generated_mobile_contract/panel_series.json",
            "generated_mobile_contract/panel_status_list.json",
            "generated_mobile_contract/panel_table.json",
            "generated_mobile_contract/panel_value.json",
            "generated_mobile_contract/query_alerts.json",
            "generated_mobile_contract/query_cameras.json",
            "generated_mobile_contract/query_devices.json",
            "generated_mobile_contract/query_events.json",
            "generated_mobile_contract/query_flows.json",
            "generated_mobile_contract/query_interfaces.json",
            "generated_mobile_contract/query_logs.json",
            "generated_mobile_contract/query_metrics.json",
            "generated_mobile_contract/query_series.json",
            "generated_mobile_contract/query_spans.json",
            "generated_mobile_contract/query_traces.json",
        ],
        app = ":erlang_app",
        renderer = "test/fixtures/mobile_contract.exs",
    )

    world_browser_fixture(
        name = "million_world_browser_fixture",
        srcs = [
            "test/fixtures/world_browser_encoder.exs",
            "//rust/topology-atlas:million_world_fixture",
        ],
        app = ":erlang_app",
        encoder = "test/fixtures/world_browser_encoder.exs",
        tags = ["manual"],
        world = "//rust/topology-atlas:million_world_fixture",
    )

    # Declared write-back for physical-GPU validation of the RBE-built fixture.
    write_source_files(
        name = "million_world_browser_fixture_export",
        diff_test = False,
        files = {"million_world_browser_fixture.json": ":million_world_browser_fixture"},
        tags = ["manual"],
    )

    # Read by //build/contracts:first_party_plugin_cosign_key_consistency_test. config/ has no BUILD file of its
    # own, so the file lives in this package. It is already swept up by the `config/**` globs in
    # :deps_srcs and :unit_tests, but naming it here is deliberate: relying on incidental
    # filegroup membership would break the test the moment one of those globs is reorganised.
    native.exports_files(["config/config.exs"])

    copy_to_bin(
        name = "camera_shell_logo",
        srcs = ["priv/static/images/logo-animated.svg"],
    )

    copy_to_bin(
        name = "camera_timeline_logo",
        srcs = ["priv/static/images/vantage-mark.png"],
    )

    js_library(
        name = "network_performance_sample_fixtures",
        srcs = [
            "priv/dashboard-packages/network-performance/sample-frames.json",
            "priv/dashboard-packages/network-performance/sample-settings.json",
        ],
        visibility = ["//elixir/web-ng/assets:__pkg__"],
    )

    js_library(
        name = "web_rum_sample_fixtures",
        srcs = [
            "priv/dashboard-packages/web-rum/sample-frames.json",
            "priv/dashboard-packages/web-rum/sample-settings.json",
        ],
        visibility = ["//elixir/web-ng/assets:__pkg__"],
    )

    # Standalone HEEx templates scanned at runtime by TimestampFormatterInventoryTest.
    # Keep this a named input so a broad unit-test data-glob refactor cannot silently
    # remove production templates from the audit.
    native.filegroup(
        name = "timestamp_formatter_audit_heex_srcs",
        srcs = native.glob(
            ["lib/**/*.heex"],
            allow_empty = True,
        ),
    )

    # Read by //integration_tests/srql_parity:srql_parity_test (task 1.5 of the
    # extend-starrocks-to-all-telemetry change): every SRQL chart query a checked-in dashboard or
    # dashboard package defines for a warehouse-served entity must have a parity inventory entry.
    # A named input, so a refactor of the broader globs cannot silently drop definitions from the audit.
    native.filegroup(
        name = "srql_dashboard_definitions",
        srcs = native.glob(
            [
                "priv/dashboards/**/*.json",
                "priv/dashboard-packages/**/*.json",
            ],
        ),
    )

    # Read as source by //build:logger_metadata_contract_test, which checks the metadata keys of
    # every Logger.warning/error call. Kept separate from :srcs so the test's inputs are only
    # the files it parses.
    native.filegroup(
        name = "logger_call_site_srcs",
        srcs = native.glob(["lib/**/*.ex"]),
    )

    native.filegroup(
        name = "srcs",
        srcs = native.glob(
            ["**"],
            exclude = [
                "bazel-*",
                "web_ng_*.bzl",
                "million_world_browser_fixture.json",
                "camera_recordings_browser_fixture.html",
                "_build/**",
                "assets/**",
                "deps/**",
                "native/**/target/**",
                "node_modules/**",
                "priv/plts/**",
                "tmp/**",
                ".git/**",
            ],
        ) + [
            # assets/ is its own package now (it owns pnpm-lock.yaml for npm_translate_lock),
            # and a glob does not cross a package boundary. Without this label the assets would
            # drop out of every consumer silently -- the excluded "assets/**" above is there to
            # make that fact explicit rather than implied.
            "//elixir/web-ng/assets:all_srcs",
        ],
    )

    native.filegroup(
        name = "deps_srcs",
        srcs = [
            "mix.exs",
            "mix.lock",
        ] + native.glob(["config/**"]),
    )

    # What `mix compile` actually needs -- :srcs minus the test files it never compiles.
    # See the long note on //elixir/serviceradar_core:compile_srcs; the reasoning is identical.
    # mix.exs:54 is `elixirc_paths(:test), do: ["lib", "test/support"]`, so 324 of the 343 files
    # under test/ were declared inputs that the application never reads, and touching any one of
    # them rebuilt this app plus everything downstream of it.
    native.filegroup(
        name = "compile_srcs",
        srcs = native.glob(
            ["**"],
            exclude = [
                "bazel-*",
                "web_ng_*.bzl",
                "million_world_browser_fixture.json",
                "camera_recordings_browser_fixture.html",
                "_build/**",
                "assets/**",
                "deps/**",
                "native/**/target/**",
                "node_modules/**",
                "priv/plts/**",
                "tmp/**",
                ".git/**",
                "test/**",
            ],
        ) + native.glob(
            ["test/support/**"],
            allow_empty = True,
        ) + [
            # Same reason as :srcs -- assets/ is its own package and a glob cannot cross the
            # boundary, so the label is named explicitly.
            "//elixir/web-ng/assets:all_srcs",
        ],
    )

    # The release RECIPE, as opposed to the release CONTENTS: mix.exs supplies releases/0,
    # config/ and rel/ supply what `mix release` renders. Compiled code is not here -- it
    # reaches the release through the ErlangAppInfo closure of :erlang_app_prod.
    native.filegroup(
        name = "release_recipe",
        srcs = [
            "mix.exs",
            "mix.lock",
        ] + native.glob(
            [
                "config/**",
                "rel/**",
            ],
            allow_empty = True,
        ),
    )

    # Read by Tailwind, not by Elixir. css/app.css declares
    # `@source "../../lib/serviceradar_web_ng_web"`, so v4 scans these templates to decide
    # which utility classes to emit; without them as declared inputs the stylesheet builds
    # clean and nearly empty, and the change would not invalidate the CSS bundle.
    #
    # copy_to_bin, not a plain filegroup: rules_js stages every src of a js_run_binary through
    # copy_to_bin, which refuses a source file owned by a different package. Copying them here,
    # in their own package, makes them bazel-out files that //elixir/web-ng/assets can consume.
    # It also lands them at bazel-out/.../elixir/web-ng/lib/..., which is exactly where
    # `@source "../../lib/serviceradar_web_ng_web"` resolves from the assets working directory.
    copy_to_bin(
        name = "web_templates",
        srcs = native.glob(
            [
                "lib/serviceradar_web_ng_web/**/*.ex",
                "lib/serviceradar_web_ng_web/**/*.heex",
            ],
            allow_empty = True,
        ),
    )

    # Static files that are committed rather than generated. mix_release preserved these by
    # copying them aside before wiping priv/static; as a target they are just inputs.
    #
    # The excludes are the gitignored outputs of the local asset loop AGENTS.md documents:
    # `npm run build:js` / `build:css` write priv/static/assets, `mix phx.digest` writes
    # cache_manifest.json. Neither exists in a clean CI checkout, so the glob only picks them
    # up on a developer's machine -- where they collide with the Bazel-built bundles that
    # //elixir/web-ng/assets:static_undigested already gets from :css_bundle and :js_bundle,
    # taking down `make test`. Do NOT reach for allow_overwrites instead: it resolves the
    # collision by source order, which would let a stale local bundle shadow the one Bazel
    # just built.
    native.filegroup(
        name = "static_files",
        srcs = native.glob(
            ["priv/static/**"],
            allow_empty = True,
            exclude = [
                "priv/static/assets/**",
                "priv/static/cache_manifest.json",
            ],
        ),
    )
