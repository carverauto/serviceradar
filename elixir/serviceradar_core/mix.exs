defmodule ServiceRadarCore.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/carverauto/serviceradar"

  def project do
    [
      app: :serviceradar_core,
      version: @version,
      elixir: "~> 1.17",
      compilers: boundary_compilers() ++ Mix.compilers(),
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() != :dev,
      deps: deps(),
      aliases: aliases(),
      dialyzer: [ignore_warnings: ".dialyzer_ignore.exs", plt_add_apps: [:mix]],

      # Docs
      name: "ServiceRadar Core",
      source_url: @source_url,
      docs: docs(),

      # Package
      description: description(),
      package: package(),
      # Keep Hex's advisory gate aligned with the documented, temporary
      # exceptions in .deps_audit_ignore. See that file for mitigations and
      # removal criteria for each advisory.
      hex: [
        ignore_advisories: [
          "EEF-CVE-2026-95105"
        ]
      ]
    ]
  end

  def application do
    [
      extra_applications: [
        :logger,
        :ssl,
        # Required by ServiceRadar.HTTP.EgressClient's :httpc transport.
        :inets,
        :crypto,
        :public_key,
        :swoosh,
        :telemetry,
        # Start :opentelemetry_exporter (and its :grpcbox / :gproc dependency)
        # before :opentelemetry so otel_batch_processor's initial
        # :serviceradar_otel_exporter_traces_otlp.init/1 does not hit :badarg on
        # a missing gproc ETS table at boot.
        :opentelemetry_exporter,
        :opentelemetry,
        :opentelemetry_experimental,
        :ash_state_machine
      ],
      mod: {ServiceRadar.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp boundary_compilers do
    # dev/test only. Under :prod this is pure cost with a sharp edge: the boundary compiler
    # calls Boundary.Definition.get/2 for EVERY module of every checked app, which reaches
    # `boundary.__info__(:attributes)` and so forces each module to load. For a module backed
    # by a Rustler NIF that runs @on_load -- and cross-compiling to arm64 means dlopen()ing an
    # aarch64 .so on the amd64 build machine, which glibc reports as
    # "cannot open shared object file: No such file or directory" (elf/dl-load.c sets ENOENT
    # by hand on an e_machine mismatch). The compile then dies in :boundary with
    # `function ...Native.__info__/1 is undefined`, naming neither NIFs nor architecture.
    #
    # Nothing is lost: boundary checks run in dev and test, which is where `make test` and the
    # editor exercise them. //elixir/datasvc has been written this way already.
    if Mix.env() in [:dev, :test], do: [:boundary], else: []
  end

  defp deps do
    [
      {:serviceradar_recording_metadata, path: "../serviceradar_recording_metadata"},
      {:serviceradar_recording_control, path: "../serviceradar_recording_control"},
      # SRQL shared library for query parsing and execution
      {:palisade, path: "../palisade"},
      {:serviceradar_srql, path: "../serviceradar_srql"},

      # Ash Framework
      # CVE-2026-67579: keyset cursor injection is fixed in 3.31.3.
      # EEF-CVE-2026-93477: private action arguments settable through bulk
      # update/destroy input is fixed in 3.33.11.
      # CVE-2026-94201: filtering on an atom created atoms; fixed in 3.34.3.
      # EEF-CVE-2026-101028: Ash.count/exists/aggregate skipping related
      # resources' read policies in filters and sorts; fixed in 3.34.6.
      # CVE-2026-124283: fixed in 3.38.0.
      # EEF-CVE-2026-141257, -149518, -137158, -137151: authorization bypasses;
      # fixed in 3.42.1.
      # EEF-CVE-2026-133554, -140865, -147603, -147785, -154312, -155842:
      # policy and field-policy disclosure fixes; fixed in 3.43.0.
      {:ash, "~> 3.43.0"},
      # The floors below are the first releases carrying the fixes for the Hex
      # advisories open against the previously locked versions
      # (`mix hex.audit`); do not lower them. The ash_postgres floor covers
      # EEF-CVE-2026-115627 and EEF-CVE-2026-115635.
      {:ash_postgres, "~> 2.15 and >= 2.15.2"},
      {:ash_oban, "~> 0.8.14"},
      {:ash_state_machine, "~> 0.2"},
      # EEF-CVE-2026-154051 (GHSA-6f3x-5xr2-7x23): fixed in 1.9.0.
      {:ash_json_api, "~> 1.9"},
      {:ash_paper_trail, "~> 0.7.0"},
      {:ash_events, "~> 0.7.0"},
      {:open_api_spex, "~> 3.16"},
      # EEF-CVE-2026-133564: the table parameter could point a resource at any
      # database table; fixed in 1.5.2.
      {:ash_admin, "~> 1.5 and >= 1.5.2"},
      {:ash_cloak, "~> 0.4"},
      {:cloak, "~> 1.1"},

      # Database
      # CVE-2026-133555: fixed in 2.10.3.
      {:db_connection, "~> 2.10.3"},
      {:ecto_sql, "~> 3.10"},
      {:postgrex, ">= 0.0.0"},
      # StarRocks Frontend query port (MySQL protocol). Stream Load stays HTTP.
      {:myxql, "~> 0.8"},

      # Distributed systems
      {:horde, "~> 0.9"},
      {:libcluster, "~> 3.4"},

      # Background jobs
      {:oban, "~> 2.18"},

      # NATS JetStream for event publishing
      {:gnat, "~> 1.15"},
      {:connection, path: "../../third_party/hex_vendored/connection", override: true},

      # Broadway for high-throughput event processing
      {:broadway, "~> 1.1"},
      {:broadway_dashboard, "~> 0.4"},

      # gRPC client for serviceradar-sync communication
      {:grpc, "~> 1.0"},
      # grpc 1.0 made transport adapters optional and pins the default Gun
      # adapter to `~> 2.2.0`. Keep gun on the CVE-patched 2.4 line and force
      # it via override so the default Gun client adapter stays available.
      {:gun, "~> 2.4", override: true},
      # membrane_webrtc_plugin requires websock_adapter ~> 0.5.0. Bazel builds
      # one copy of each Hex package, so the other apps stay on that line.
      {:websock_adapter, "~> 0.5.0", override: true},
      {:protobuf, "~> 0.17.1", override: true},

      # Telemetry
      {:telemetry, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"},

      # OpenTelemetry SDK, API, and OTLP exporter
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry_exporter, "~> 1.10"},
      {:opentelemetry, "~> 1.7"},

      # OpenTelemetry auto-instrumentation libraries
      {:opentelemetry_phoenix, "~> 2.0"},
      {:opentelemetry_bandit, "~> 0.2"},
      {:opentelemetry_ecto, "~> 1.2"},
      {:opentelemetry_oban,
       path: "../../third_party/hex_vendored/opentelemetry_oban", override: true},
      # Override: opentelemetry_oban declares ~> 0.2 but works fine with 1.27;
      # upstream fix pending (open-telemetry/opentelemetry-erlang-contrib#528).
      {:opentelemetry_semantic_conventions, "~> 1.27", override: true},

      # OTLP log export via OTP :logger handler
      {:opentelemetry_experimental, "~> 0.5.1"},
      {:opentelemetry_api_experimental, "~> 0.5.1"},

      # Utilities
      {:jason, "~> 1.4"},
      {:rustler, "~> 0.38"},
      {:ex_json_schema, "~> 0.10"},
      {:elixir_uuid, path: "../../third_party/hex_vendored/elixir_uuid"},
      {:file_system, "~> 1.0"},
      {:yaml_elixir, "~> 2.13"},
      {:req, "~> 0.7"},
      {:mint, "~> 1.12"},
      # Bundle CA certs for minimal containers (core-elx/web-ng releases) so HTTPS works.
      {:castore, "~> 1.0"},
      {:geolix_adapter_mmdb2, "~> 0.6.0"},

      # Policy SAT solver for Ash policies
      {:simple_sat, "~> 0.1"},

      # Email (auth senders and the native notification email transport).
      # `gen_smtp` is what makes `Swoosh.Adapters.SMTP` exist at runtime: swoosh
      # declares it *optional*, so without it an SMTP relay configuration
      # compiles, deploys, and then fails at the first send. It is a direct
      # dependency rather than an optional one for exactly that reason.
      {:swoosh, "~> 1.30"},
      {:gen_smtp, "~> 1.2"},

      # Password hashing (for authentication)
      {:bcrypt_elixir, "~> 3.0"},

      # Development & Testing
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ash_credo, "~> 0.7", only: [:dev, :test], runtime: false},
      {:boundary, "~> 0.10.4", runtime: false},
      {:ex_dna, "~> 1.3", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.2.0", only: [:dev, :test], runtime: false},
      {:styler, "~> 1.11", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sourceror, "~> 1.7", only: [:dev, :test], runtime: false},
      {:jump_credo_checks, "~> 0.1", only: [:dev], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      # Don't require database for unit tests - integration tests can use ecto.setup first
      test: ["test"]
    ]
  end

  defp description do
    """
    Core business logic for ServiceRadar distributed monitoring platform.
    Contains Ash domains (Identity, Inventory, Infrastructure, Monitoring, Edge),
    cluster management, partition-namespaced registries, and mTLS certificate helpers.
    """
  end

  defp package do
    [
      maintainers: ["CarverAuto"],
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv .formatter.exs mix.exs README.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md"],
      groups_for_modules: [
        "Ash Domains": [
          ServiceRadar.Identity,
          ServiceRadar.Inventory,
          ServiceRadar.Infrastructure,
          ServiceRadar.Monitoring,
          ServiceRadar.Edge,
          ServiceRadar.NetworkDiscovery
        ],
        Cluster: [
          ServiceRadar.Cluster,
          ServiceRadar.ClusterSupervisor,
          ServiceRadar.ClusterHealth
        ],
        Registry: [
          ServiceRadar.GatewayRegistry,
          ServiceRadar.AgentRegistry
        ],
        SPIFFE: [
          ServiceRadar.SPIFFE
        ]
      ]
    ]
  end
end
