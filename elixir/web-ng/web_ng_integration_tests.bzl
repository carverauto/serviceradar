"""Declare the database integration targets and suites."""

load("@rules_elixir//:ex_unit_test.bzl", "ex_unit_test")
load("@serviceradar//build:integration_tests.bzl", "requires_shared_fixture")
load(
    "//build:web_ng_db_lanes.bzl",
    "WEB_NG_NETWORKS_LIVE_LANES",
    "WEB_NG_PLUGIN_CONFIG_CLI_LANE",
    "WEB_NG_TOPOLOGY_ATLAS_LANES",
)
load(":web_ng_network_sources.bzl", "NETWORKS_LIVE_DB_SHARD_SRCS")

def web_ng_integration_tests():
    """Declare the database integration targets and suites."""
    [
        ex_unit_test(
            name = "networks_live_db_test_{}".format(index),
            size = "enormous",
            srcs = shard_srcs,
            data = native.glob(
                [
                    "config/**",
                    "lib/**",
                    "priv/**",
                    "test/**",
                ],
                allow_empty = True,
                exclude = [
                    "priv/plts/**",
                    "test/**/*_test.exs",
                ],
            ) + [
                "//build:elixir_test_config_loader.exs",
                "//build:run_id_file",
                "//config/environments:ci_binpb",
                "//elixir/serviceradar_core:config/test_database_guard.exs",
                "//elixir/serviceradar_core:test/db/fixture_config.exs",
                "//elixir/serviceradar_core:test/db/integration_env.exs",
                "//elixir/serviceradar_core:test/db/integration_env_config.exs",
            ] + ([
                "//elixir/serviceradar_core_elx:recording_browser_fixture",
                "//third_party/membrane:media_test_tools",
            ] if "test/integration/camera_media_upload_db_test.exs" in shard_srcs else []) + ([
                "//rust/telemetry-writer:telemetry_row_fixture",
            ] if "test/phoenix/live/device_live/workload_metrics_db_test.exs" in shard_srcs else []) + ([
                "//contracts/mobile:query_texts",
            ] if "test/app_domain/mobile_queries_db_test.exs" in shard_srcs else []) + ([
                "//go/cmd/cli:srctl",
            ] if "test/phoenix/controllers/api/collector_controller_test.exs" in shard_srcs else []),
            elixir_opts = [
                "-r",
                "../serviceradar_core/test/db/integration_env.exs",
                "-r",
                "../../build/elixir_test_config_loader.exs",
                "-r",
                "test/db/networks_live_db_test_helper.exs",
            ],
            env = {
                "SERVICERADAR_REQUIRE_DB_TESTS": "1",
                "SERVICERADAR_TEST_DATABASE_OWNERSHIP_TIMEOUT_MS": "600000",
                "SERVICERADAR_TEST_DB_SHARD": lane,
                # A single RBAC LiveView mount starts three async database loads. Keep
                # enough connections for that fan-out plus the endpoint's own request
                # and application processes; the 15-second query timeout still catches
                # a real hang.
                "TEST_CNPG_POOL_SIZE": "8",
                "TEST_CNPG_QUEUE_INTERVAL_MS": "10000",
                "TEST_CNPG_QUEUE_TARGET_MS": "10000",
            },
            tags = [
                "integration_test",
                "manual",
            ],
            target_compatible_with = requires_shared_fixture(),
            deps = [
                ":erlang_app",
                "//config/manager_config/elixir:manager",
                "//config/manager_secret/elixir:secret",
            ] + (["//elixir/serviceradar_core_elx:erlang_app"] if "test/integration/camera_media_upload_db_test.exs" in shard_srcs else []),
        )
        for index, (lane, shard_srcs) in enumerate(zip(WEB_NG_NETWORKS_LIVE_LANES, NETWORKS_LIVE_DB_SHARD_SRCS))
    ]

    native.test_suite(
        name = "networks_live_db_test",
        tags = ["manual"],
        tests = [
            ":networks_live_db_test_{}".format(index)
            for index in range(len(WEB_NG_NETWORKS_LIVE_LANES))
        ],
    )

    # CLI-to-real-HTTP acceptance on its own disposable clone. The CLI and runtime are
    # declared tools.
    ex_unit_test(
        name = "plugin_config_cli_db_test",
        size = "large",
        srcs = ["test/integration/plugin_config_cli_test.exs"],
        data = native.glob(
            [
                "config/**",
                "lib/**",
                "priv/**",
                "test/**",
            ],
            exclude = [
                "priv/plts/**",
                "test/**/*_test.exs",
            ],
        ) + [
            "//build:elixir_test_config_loader.exs",
            "//build:run_id_file",
            "//config/environments:ci_binpb",
            "//elixir/serviceradar_core:config/test_database_guard.exs",
            "//elixir/serviceradar_core:test/db/fixture_config.exs",
            "//elixir/serviceradar_core:test/db/integration_env.exs",
            "//elixir/serviceradar_core:test/db/integration_env_config.exs",
            "//js/cli:plugin_config_cli",
            "//js/cli:plugin_config_cli_runfiles_path",
        ],
        elixir_opts = [
            "-r",
            "../serviceradar_core/test/db/integration_env.exs",
            "-r",
            "../../build/elixir_test_config_loader.exs",
            "-r",
            "test/db/plugin_config_cli_test_helper.exs",
        ],
        env = {
            "SERVICERADAR_REQUIRE_DB_TESTS": "1",
            "SERVICERADAR_TEST_DATABASE_OWNERSHIP_TIMEOUT_MS": "600000",
            "SERVICERADAR_TEST_DB_SHARD": WEB_NG_PLUGIN_CONFIG_CLI_LANE,
            "TEST_CNPG_POOL_SIZE": "8",
        },
        tags = [
            "integration_test",
            "manual",
        ],
        target_compatible_with = requires_shared_fixture(),
        tools = ["//js/cli:plugin_config_cli"],
        deps = [
            ":erlang_app",
            "//config/manager_config/elixir:manager",
            "//config/manager_secret/elixir:secret",
        ],
    )

    # See test/integration/starrocks/mtr_reader_parity_test.exs for reader coverage
    # and fixture ownership. Only the SrqlParity action supplies both live backends
    # and their credentials. It runs this manual target after the Rust harness.
    # requires_shared_fixture() gates execution on --//build:enable_integration_tests
    # without connecting the readers to the shared application database.
    ex_unit_test(
        name = "mtr_reader_parity_test",
        size = "enormous",
        srcs = [
            "test/integration/starrocks/mtr_reader_parity_test.exs",
        ],
        data = [
            "test/db/mtr_reader_parity_test_helper.exs",
            "//elixir/serviceradar_core:schema_template_baseline_sql",
        ],
        elixir_opts = [
            "-r",
            "test/db/mtr_reader_parity_test_helper.exs",
        ],
        tags = [
            "external",
            "integration_test",
            "manual",
            "no-remote-cache",
            "requires-network",
        ],
        target_compatible_with = requires_shared_fixture(),
        deps = [
            ":erlang_app",
        ],
    )

    # The topology control lane uses only the Repo, and seeds the built-in role profiles itself.
    # The replica lifecycle file dominates its runtime, so it is its own shard; each shard owns
    # its own disposable clone and the BazelCI web-ng DB action runs them concurrently. Its helper
    # rejects an empty selection of authorization/inventory/health cases.
    atlas_sources = [
        [
            "test/app_domain/topology/runtime_graph_virtualization_inventory_test.exs",
            "test/phoenix/topology/bitmap_queries_db_test.exs",
            "test/phoenix/topology/world_health_source_db_test.exs",
        ],
        [
            "test/phoenix/topology/bitmap_replica_lifecycle_db_test.exs",
        ],
    ]

    [
        ex_unit_test(
            name = "topology_atlas_db_test_{}".format(index),
            size = "enormous",
            srcs = shard_srcs,
            data = native.glob(
                [
                    "config/**",
                    "lib/**",
                    "priv/**",
                    "test/**",
                ],
                allow_empty = True,
                exclude = [
                    "priv/plts/**",
                    "test/**/*_test.exs",
                ],
            ) + [
                "//build:elixir_test_config_loader.exs",
                "//build:run_id_file",
                "//config/environments:ci_binpb",
                "//elixir/serviceradar_core:config/test_database_guard.exs",
                "//elixir/serviceradar_core:test/db/fixture_config.exs",
                "//elixir/serviceradar_core:test/db/integration_env.exs",
                "//elixir/serviceradar_core:test/db/integration_env_config.exs",
            ],
            elixir_opts = [
                "-r",
                "../serviceradar_core/test/db/integration_env.exs",
                "-r",
                "../../build/elixir_test_config_loader.exs",
                "-r",
                "test/db/topology_atlas_db_test_helper.exs",
            ],
            env = {
                "SERVICERADAR_REQUIRE_DB_TESTS": "1",
                "SERVICERADAR_TEST_DATABASE_OWNERSHIP_TIMEOUT_MS": "600000",
                "SERVICERADAR_TEST_DB_SHARD": lane,
                "TEST_CNPG_POOL_SIZE": "4",
                "TEST_CNPG_QUEUE_INTERVAL_MS": "10000",
                "TEST_CNPG_QUEUE_TARGET_MS": "10000",
            },
            tags = [
                "integration_test",
                "manual",
            ],
            target_compatible_with = requires_shared_fixture(),
            deps = [
                ":erlang_app",
                "//config/manager_config/elixir:manager",
                "//config/manager_secret/elixir:secret",
            ],
        )
        for index, (lane, shard_srcs) in enumerate(zip(WEB_NG_TOPOLOGY_ATLAS_LANES, atlas_sources))
    ]

    native.test_suite(
        name = "topology_atlas_db_test",
        tags = ["manual"],
        tests = [
            ":topology_atlas_db_test_{}".format(index)
            for index in range(len(WEB_NG_TOPOLOGY_ATLAS_LANES))
        ],
    )

    # Manual full-server acceptance. Both peer replicas in a variant share one
    # guarded clone; each dispatch selects one variant in the existing diagnostic lifecycle.
    # Every variant seeds the run's dedicated serial_1 clone, never a web-ng lane
    # clone, and the lifecycle's clone drop owns its data cleanup.
    scale_data = native.glob(
        [
            "config/**",
            "lib/**",
            "priv/**",
            "test/integration/topology_bitmap_scale/**",
        ],
        exclude = ["priv/plts/**"],
    ) + ["//build:elixir_test_config_loader.exs"]

    ex_unit_test(
        name = "topology_bitmap_scale_harness_test",
        srcs = [
            "test/integration/topology_bitmap_scale_acceptance_test.exs",
            "test/integration/topology_bitmap_scale_harness_test.exs",
        ],
        data = scale_data,
        elixir_opts = [
            "-r",
            "../../build/elixir_test_config_loader.exs",
            "-r",
            "test/integration/topology_bitmap_scale/harness_helper.exs",
        ],
        target_compatible_with = ["@platforms//os:linux"],
        deps = [
            ":erlang_app",
            "@hexpm//:gun",
        ],
    )

    [
        ex_unit_test(
            name = "topology_bitmap_scale_" + distribution + "_acceptance",
            size = "enormous",
            timeout = "eternal",
            srcs = ["test/integration/topology_bitmap_scale_acceptance_test.exs"],
            data = scale_data + [
                "test/db/topology_atlas_db_test_helper.exs",
                "test/db/topology_bitmap_scale_test_helper.exs",
                "//build:run_id_file",
                "//config/environments:ci_binpb",
                "//elixir/serviceradar_core:config/test_database_guard.exs",
                "//elixir/serviceradar_core:test/db/fixture_config.exs",
                "//elixir/serviceradar_core:test/db/integration_env.exs",
                "//elixir/serviceradar_core:test/db/integration_env_config.exs",
            ],
            elixir_opts = [
                "-r",
                "../serviceradar_core/test/db/integration_env.exs",
                "-r",
                "../../build/elixir_test_config_loader.exs",
                "-r",
                "test/db/topology_bitmap_scale_test_helper.exs",
            ],
            env = {
                "SERVICERADAR_REQUIRE_DB_TESTS": "1",
                "SERVICERADAR_TEST_DATABASE_OWNERSHIP_TIMEOUT_MS": "3600000",
                "SERVICERADAR_TEST_DB_SHARD": "serial_1",
                "TEST_CNPG_POOL_SIZE": "8",
                "TOPOLOGY_BITMAP_SCALE_ORDINALS": distribution,
            },
            tags = [
                "acceptance_test",
                "integration_test",
                "manual",
                "no-remote-cache",
            ],
            target_compatible_with = requires_shared_fixture(),
            deps = [
                ":erlang_app",
                "//config/manager_config/elixir:manager",
                "//config/manager_secret/elixir:secret",
                "@hexpm//:gun",
            ],
        )
        for distribution in [
            "compact",
            "sparse",
        ]
    ]

    native.test_suite(
        name = "topology_bitmap_scale_acceptance",
        tags = ["manual"],
        tests = [
            ":topology_bitmap_scale_compact_acceptance",
            ":topology_bitmap_scale_sparse_acceptance",
        ],
    )

    # Real loopback HTTP upgrades and concurrent WebSockets; isolated peer VM owns
    # server CPU/RSS accounting. No database, browser, or production feature toggle.
    ex_unit_test(
        name = "bitmap_websocket_transport_test",
        size = "medium",
        srcs = ["test/transport/bitmap_websocket_transport_test.exs"],
        data = native.glob(
            ["test/transport/*.exs"],
            exclude = ["test/transport/*_test.exs"],
        ),
        elixir_opts = [
            "-r",
            "test/transport/bitmap_transport_helper.exs",
        ],
        tags = [
            "integration_test",
            "manual",
            "no-remote-cache",
        ],
        target_compatible_with = ["@platforms//os:linux"],
        deps = [":erlang_app"],
    )

    ex_unit_test(
        name = "ncm_isolated_test",
        srcs = ["test/integration/ncm_isolated_test.exs"],
        data = native.glob(["config/**"]) + [
            "//build:elixir_test_config_loader.exs",
            "//docker/images:cnpg_postgresql_18_rootfs_tar",
            "//elixir/serviceradar_core:migrations",
            "@nats_server_linux_amd64//:nats_server",
        ],
        elixir_opts = ["-r", "../../build/elixir_test_config_loader.exs"],
        tags = ["integration_test", "manual"],
        target_compatible_with = ["@platforms//os:linux", "@platforms//cpu:x86_64"],
        deps = [":erlang_app"],
    )
