defmodule ServiceRadar.EventWriter.HorizonBgpPathSenseTest do
  @moduledoc """
  Clean-room opaque-box E2E tests for Horizon PathSense generic OCSF
  `unmapped` fields (`pathsense_score`, `pathsense_band`,
  `pathsense_model_date`) across `HorizonProjection`, `Rows.encode`,
  `Schema`, and `SchemaMigrator` (Contract D / Feature F6).
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.Rows
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.SchemaMigrator
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.HorizonProjection

  # ----------------------------------------------------------------------------
  # Helpers
  # ----------------------------------------------------------------------------

  defp ocsf_row(payload) do
    Events.parse_message(%{
      data: Jason.encode!(payload),
      metadata: %{subject: "events.ocsf.processed"}
    })
  end

  defp bgp_anomaly_row(id, unmapped_overrides \\ %{}, time \\ "2026-12-03T16:05:00Z") do
    unmapped =
      Map.merge(
        %{
          "event_id" => id,
          "kind" => "hijack",
          "level" => "critical",
          "covering_prefix" => "198.51.100.0/24",
          "origin_asn" => 64_512,
          "as_path" => [64_500, 64_512],
          "rpki_status" => "invalid",
          "caida_leak_inference" => "none"
        },
        unmapped_overrides
      )

    ocsf_row(%{
      "id" => "horizon.bgp_anomalies:#{id}",
      "time" => time,
      "class_uid" => 1008,
      "category_uid" => 1,
      "type_uid" => 100_801,
      "activity_id" => 1,
      "severity_id" => 5,
      "log_name" => "horizon.bgp_anomaly",
      "log_provider" => "horizon.bgp_anomalies",
      "unmapped" => unmapped
    })
  end

  defp bgp_watchlist_row(id, unmapped_overrides \\ %{}, time \\ "2026-12-03T16:10:00Z") do
    unmapped =
      Map.merge(
        %{
          "event_id" => id,
          "watchlist_id" => "wl-edge-1",
          "label" => "Prod Edge Prefix",
          "level" => "warning",
          "event_type" => "origin_change",
          "watched_prefix" => "203.0.113.0/24",
          "observed_prefix" => "203.0.113.0/24",
          "covering_prefix" => "203.0.113.0/24",
          "observed_origin_asn" => 64_555,
          "observed_as_path" => [64_501, 64_555]
        },
        unmapped_overrides
      )

    ocsf_row(%{
      "id" => "horizon.bgp_watchlist:#{id}:1764778200000",
      "time" => time,
      "class_uid" => 1008,
      "category_uid" => 1,
      "type_uid" => 100_801,
      "activity_id" => 1,
      "severity_id" => 4,
      "log_name" => "horizon.bgp_watchlist",
      "log_provider" => "horizon.bgp_watchlist",
      "unmapped" => unmapped
    })
  end

  defp bgp_events_create_ddl do
    Schema.migrations()
    |> Enum.flat_map(& &1.statements)
    |> Enum.find(&(&1 =~ ~r/^CREATE TABLE IF NOT EXISTS serviceradar\.horizon_bgp_events \(/))
  end

  defp bgp_events_ddl_columns do
    ~r/^\s+`?(\w+)`? [A-Z]/m
    |> Regex.scan(bgp_events_create_ddl())
    |> Enum.map(&List.last/1)
    |> Enum.sort()
  end

  defp bgp_events_not_null_columns do
    ~r/^\s+`?(\w+)`? [A-Z][^\n]*\bNOT NULL\b/m
    |> Regex.scan(bgp_events_create_ddl())
    |> Enum.map(&List.last/1)
    |> Enum.sort()
  end

  # Minimal mock StarRocks warehouse matching schema_migrator_test.exs
  defp start_warehouse(overrides \\ %{}) do
    initial =
      Map.merge(
        %{
          backends: 3,
          compute_nodes: 0,
          ledger: [],
          columns: MapSet.new(),
          ddl: []
        },
        overrides
      )

    {:ok, agent} = Agent.start_link(fn -> initial end)
    agent
  end

  defp query_fun(agent) do
    fn sql -> Agent.get_and_update(agent, &answer(&1, sql)) end
  end

  defp result(columns, rows), do: {:ok, %{columns: columns, rows: rows}}

  defp answer(state, "SHOW BACKENDS"),
    do: {result(["BackendId", "Alive"], List.duplicate([1, "true"], state.backends)), state}

  defp answer(state, "SHOW COMPUTE NODES"),
    do: {result(["BackendId", "Alive"], List.duplicate([1, "true"], state.compute_nodes)), state}

  defp answer(state, "SELECT version FROM " <> _),
    do: {result(["version"], Enum.map(state.ledger, &[&1])), state}

  defp answer(state, "SELECT 1 FROM information_schema.columns" <> _ = sql) do
    [_, column] = Regex.run(~r/column_name = '([a-z_]+)'/, sql)
    rows = if MapSet.member?(state.columns, column), do: [[1]], else: []
    {result(["1"], rows), state}
  end

  defp answer(state, "SELECT TABLE_NAME, PARTITION_KEY" <> _),
    do: {result(["TABLE_NAME", "PARTITION_KEY"], []), state}

  defp answer(state, "SHOW ALTER TABLE COLUMN" <> _),
    do: {result(["State"], [["FINISHED"]]), state}

  defp answer(state, "SHOW ALTER TABLE OPTIMIZE" <> _),
    do: {result(["State"], [["FINISHED"]]), state}

  defp answer(state, "INSERT INTO " <> _ = sql) do
    [_, version] = Regex.run(~r/VALUES \((\d+),/, sql)
    {result([], []), %{state | ledger: state.ledger ++ [String.to_integer(version)]}}
  end

  defp answer(state, sql) do
    case Regex.run(~r/ADD COLUMN `?([a-z_]+)`?/, sql) do
      [_, column] ->
        {result([], []),
         %{state | columns: MapSet.put(state.columns, column), ddl: state.ddl ++ [sql]}}

      nil ->
        {result([], []), %{state | ddl: state.ddl ++ [sql]}}
    end
  end

  defp migrate(agent, opts) do
    [
      query: query_fun(agent),
      try_lock: fn fun -> fun.(fn -> :ok end) end,
      database: "serviceradar",
      sleep: fn _ms -> :ok end,
      workload_groups: fn _query -> :ok end
    ]
    |> Keyword.merge(opts)
    |> SchemaMigrator.migrate()
  end

  # ----------------------------------------------------------------------------
  # Tier 1 (F6): Core Happy Paths
  # ----------------------------------------------------------------------------

  describe "Tier 1 — PathSense projection, encoding, and DDL parity" do
    test "F6-T1-01: OCSF horizon.bgp_anomaly with PathSense projects and encodes for Stream Load" do
      row =
        bgp_anomaly_row("bgp-ps-1", %{
          "pathsense_score" => 0.875,
          "pathsense_band" => "unusual",
          "pathsense_model_date" => "20261203"
        })

      %{bgp_events: [projected]} = HorizonProjection.build_projections([row])

      assert projected.pathsense_score == 0.875
      assert projected.pathsense_band == "unusual"
      assert projected.pathsense_model_date == "20261203"
      assert projected.raw_data["pathsense_score"] == 0.875

      [encoded] = Rows.encode(:horizon_bgp_events, [projected])
      assert encoded["pathsense_score"] == 0.875
      assert encoded["pathsense_band"] == "unusual"
      assert encoded["pathsense_model_date"] == "20261203"
      assert {:ok, _json} = Jason.encode(encoded)
    end

    test "F6-T1-02: 0044 DDL, 0047 migration, and Rows.encode(:horizon_bgp_events) match column-for-column" do
      create_ddl = bgp_events_create_ddl()
      assert is_binary(create_ddl)
      assert create_ddl =~ ~r/pathsense_score\s+DOUBLE\b/
      assert create_ddl =~ ~r/pathsense_band\s+VARCHAR\(32\)/
      assert create_ddl =~ ~r/pathsense_model_date\s+VARCHAR\(32\)/

      migration_47 = Enum.find(Schema.migrations(), &(&1.version == 47))

      assert migration_47,
             "expected StarRocks migration 0047 for horizon_bgp_events PathSense columns"

      joined = Enum.join(migration_47.statements, "\n")

      assert joined =~
               ~r/ALTER\s+TABLE\s+serviceradar\.horizon_bgp_events\s+ADD\s+COLUMN\s+pathsense_score\s+DOUBLE\s+NULL/i

      assert joined =~
               ~r/ALTER\s+TABLE\s+serviceradar\.horizon_bgp_events\s+ADD\s+COLUMN\s+pathsense_band\s+VARCHAR\(32\)\s+NULL/i

      assert joined =~
               ~r/ALTER\s+TABLE\s+serviceradar\.horizon_bgp_events\s+ADD\s+COLUMN\s+pathsense_model_date\s+VARCHAR\(32\)\s+NULL/i

      %{bgp_events: [projected]} =
        HorizonProjection.build_projections([
          bgp_anomaly_row("bgp-ddl-1", %{
            "pathsense_score" => 0.42,
            "pathsense_band" => "typical",
            "pathsense_model_date" => "20261203"
          })
        ])

      [encoded] = Rows.encode(:horizon_bgp_events, [projected])
      assert encoded |> Map.keys() |> Enum.sort() == bgp_events_ddl_columns()
    end
  end

  # ----------------------------------------------------------------------------
  # Tier 2 (F6): Boundary & Corner Cases
  # ----------------------------------------------------------------------------

  describe "Tier 2 — PathSense projection and migration boundaries" do
    test "F6-T2-01: preserves 0.0, integer 0, and string \"0.0\" as 0.0 (never nil)" do
      rows = [
        bgp_anomaly_row("bgp-zero-float", %{
          "pathsense_score" => 0.0,
          "pathsense_band" => "reference"
        }),
        bgp_anomaly_row("bgp-zero-int", %{"pathsense_score" => 0, "pathsense_band" => "reference"}),
        bgp_anomaly_row("bgp-zero-str", %{
          "pathsense_score" => "0.0",
          "pathsense_band" => "reference"
        })
      ]

      %{bgp_events: projected} = HorizonProjection.build_projections(rows)
      assert length(projected) == 3

      for item <- projected do
        assert item.pathsense_score === 0.0
        [encoded] = Rows.encode(:horizon_bgp_events, [item])
        assert encoded["pathsense_score"] === 0.0
      end
    end

    test "F6-T2-02: non-finite, malformed, negative, -0.0, and non-scalar pathsense_score coerce safely" do
      for {bad_score, idx} <-
            Enum.with_index([
              "NaN",
              "Infinity",
              "-Infinity",
              "1.0e309",
              -0.5,
              "-0.5",
              -1,
              "-1.0e-5",
              "invalid",
              "",
              %{"v" => 1},
              [1.0]
            ]) do
        row = bgp_anomaly_row("bgp-bad-#{idx}", %{"pathsense_score" => bad_score})
        %{bgp_events: [projected]} = HorizonProjection.build_projections([row])

        assert is_nil(projected.pathsense_score),
               "expected nil for invalid pathsense_score #{inspect(bad_score)}, got #{inspect(projected.pathsense_score)}"

        [encoded] = Rows.encode(:horizon_bgp_events, [projected])
        assert is_nil(encoded["pathsense_score"])
        assert {:ok, _json} = Jason.encode(encoded)
      end

      for {neg_zero, idx} <- Enum.with_index([-0.0, "-0.0"]) do
        row = bgp_anomaly_row("bgp-neg-zero-#{idx}", %{"pathsense_score" => neg_zero})
        %{bgp_events: [projected]} = HorizonProjection.build_projections([row])
        assert projected.pathsense_score === 0.0

        [encoded] = Rows.encode(:horizon_bgp_events, [projected])
        assert encoded["pathsense_score"] === 0.0
      end

      [direct_neg, direct_neg_zero] =
        Rows.encode(:horizon_bgp_events, [
          %{
            time: ~U[2026-12-03 16:05:00Z],
            event_id: "r1",
            kind: "hijack",
            level: "critical",
            prefix: "198.51.100.0/24",
            pathsense_score: -0.5
          },
          %{
            time: ~U[2026-12-03 16:05:00Z],
            event_id: "r2",
            kind: "hijack",
            level: "critical",
            prefix: "198.51.100.0/24",
            pathsense_score: -0.0
          }
        ])

      assert is_nil(direct_neg["pathsense_score"])
      assert direct_neg_zero["pathsense_score"] === 0.0
    end

    test "F6-T2-03: absent PathSense keys and explicit nils on anomaly and watchlist encode cleanly as NULL" do
      anomaly_absent = bgp_anomaly_row("bgp-absent-1")

      anomaly_nils =
        bgp_anomaly_row("bgp-nil-1", %{
          "pathsense_score" => nil,
          "pathsense_band" => nil,
          "pathsense_model_date" => nil
        })

      watchlist_absent = bgp_watchlist_row("bgp-wl-absent-1")

      %{bgp_events: projected} =
        HorizonProjection.build_projections([anomaly_absent, anomaly_nils, watchlist_absent])

      assert length(projected) == 3
      encoded_rows = Rows.encode(:horizon_bgp_events, projected)

      for encoded <- encoded_rows do
        assert is_nil(encoded["pathsense_score"])
        assert is_nil(encoded["pathsense_band"])
        assert is_nil(encoded["pathsense_model_date"])

        for col <- bgp_events_not_null_columns() do
          refute is_nil(Map.fetch!(encoded, col)),
                 "NOT NULL column #{col} must not encode as nil"
        end
      end
    end

    test "F6-T2-04: empty/non-binary strings normalize to nil and >32-byte strings null with telemetry" do
      blank_row =
        bgp_anomaly_row("bgp-blank-str", %{
          "pathsense_band" => "   ",
          "pathsense_model_date" => ""
        })

      %{bgp_events: [blank_projected]} = HorizonProjection.build_projections([blank_row])
      assert is_nil(blank_projected.pathsense_band)
      assert is_nil(blank_projected.pathsense_model_date)

      non_binary_row =
        bgp_anomaly_row("bgp-int-str", %{
          "pathsense_band" => 123,
          "pathsense_model_date" => 20_261_203
        })

      %{bgp_events: [non_binary_projected]} =
        HorizonProjection.build_projections([non_binary_row])

      assert is_nil(non_binary_projected.pathsense_band)
      assert is_nil(non_binary_projected.pathsense_model_date)

      handler = {__MODULE__, :pathsense_scalar_invalid, System.unique_integer()}
      parent = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :starrocks, :horizon_bgp_events, :scalar_invalid],
        fn event, measurements, metadata, _ -> send(parent, {event, measurements, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      oversized_band = String.duplicate("x", 48)
      oversized_date = String.duplicate("2", 48)

      oversized_row =
        bgp_anomaly_row("bgp-wide-str", %{
          "pathsense_band" => oversized_band,
          "pathsense_model_date" => oversized_date
        })

      %{bgp_events: [wide_projected]} = HorizonProjection.build_projections([oversized_row])
      [encoded] = Rows.encode(:horizon_bgp_events, [wide_projected])
      assert {:ok, _json} = Jason.encode(encoded)

      assert is_nil(encoded["pathsense_band"])
      assert is_nil(encoded["pathsense_model_date"])
      assert encoded["raw_data"]["pathsense_band"] == oversized_band
      assert encoded["raw_data"]["pathsense_model_date"] == oversized_date

      assert_received {[:serviceradar, :starrocks, :horizon_bgp_events, :scalar_invalid],
                       %{bytes: 48, max_bytes: 32}, %{field: "pathsense_band"}}

      assert_received {[:serviceradar, :starrocks, :horizon_bgp_events, :scalar_invalid],
                       %{bytes: 48, max_bytes: 32}, %{field: "pathsense_model_date"}}
    end

    test "F6-T2-06: migration 0047 adds missing columns, skips when already present, and retargets cleanly" do
      migration = Enum.find(Schema.migrations(), &(&1.version == 47))
      assert migration

      upgraded = start_warehouse()
      assert migrate(upgraded, migrations: [migration]) == {:ok, [47]}
      ddl = Agent.get(upgraded, & &1.ddl)
      assert Enum.any?(ddl, &(&1 =~ "ADD COLUMN pathsense_score"))
      assert Enum.any?(ddl, &(&1 =~ "ADD COLUMN pathsense_band"))
      assert Enum.any?(ddl, &(&1 =~ "ADD COLUMN pathsense_model_date"))

      fresh =
        start_warehouse(%{
          columns: MapSet.new(["pathsense_score", "pathsense_band", "pathsense_model_date"])
        })

      assert migrate(fresh, migrations: [migration]) == {:ok, [47]}
      fresh_ddl = Agent.get(fresh, & &1.ddl)
      refute Enum.any?(fresh_ddl, &(&1 =~ "ADD COLUMN"))
      refute Enum.any?(fresh_ddl, &(&1 =~ "horizon_bgp_events"))

      retargeted =
        Enum.map(migration.statements, &Schema.retarget(&1, "lab", 1))

      assert Enum.all?(retargeted, &String.contains?(&1, "lab.horizon_bgp_events"))
      refute Enum.any?(retargeted, &String.contains?(&1, "serviceradar."))
    end
  end

  # ----------------------------------------------------------------------------
  # Tier 4 (F6): Real-World BGP Scenarios End-to-End Projection & Encoding
  # ----------------------------------------------------------------------------

  describe "Tier 4 — Real-world BGP scenarios project and encode cleanly" do
    test "projects hijack, route leak, typical shift, reference 0.0, uncalibrated, unscored withdrawal, and watchlists" do
      rows = [
        bgp_anomaly_row(
          "bgp-s1-hijack",
          %{
            "kind" => "hijack",
            "level" => "critical",
            "covering_prefix" => "198.51.100.0/24",
            "origin_asn" => 64_512,
            "rpki_status" => "invalid",
            "pathsense_score" => 0.94,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:01:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s2-leak",
          %{
            "kind" => "route_leak",
            "level" => "warning",
            "covering_prefix" => "203.0.113.0/24",
            "origin_asn" => 64_513,
            "caida_leak_inference" => "valley_free_violation",
            "pathsense_score" => 0.62,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:02:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s3-typical",
          %{
            "kind" => "origin_change",
            "level" => "warning",
            "covering_prefix" => "192.0.2.0/24",
            "origin_asn" => 64_514,
            "pathsense_score" => 0.18,
            "pathsense_band" => "typical",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:03:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s3-uncalibrated",
          %{
            "kind" => "origin_change",
            "level" => "info",
            "covering_prefix" => "192.0.2.0/24",
            "origin_asn" => 64_517,
            "pathsense_score" => nil,
            "pathsense_band" => "uncalibrated",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:03:30Z"
        ),
        bgp_anomaly_row(
          "bgp-s4-reference",
          %{
            "kind" => "flap",
            "level" => "info",
            "covering_prefix" => "198.51.100.0/24",
            "origin_asn" => 64_515,
            "pathsense_score" => 0.0,
            "pathsense_band" => "reference",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:04:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s5-unscored",
          %{
            "kind" => "withdrawal",
            "level" => "info",
            "covering_prefix" => "203.0.113.0/24",
            "origin_asn" => 64_516,
            "as_path" => [],
            "pathsense_score" => nil,
            "pathsense_band" => "unscored",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:05:00Z"
        ),
        bgp_watchlist_row("bgp-s5-watchlist", %{}, "2026-12-03T16:06:00Z"),
        bgp_watchlist_row(
          "bgp-s5-watchlist-ps",
          %{
            "watchlist_id" => "wl-edge-1",
            "label" => "Prod Edge Prefix",
            "pathsense_score" => 0.72,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:06:30Z"
        )
      ]

      %{bgp_events: projected} = HorizonProjection.build_projections(rows)
      assert length(projected) == 8

      encoded = Rows.encode(:horizon_bgp_events, projected)
      by_id = Map.new(encoded, &{&1["event_id"], &1})

      assert by_id["bgp-s1-hijack"]["pathsense_band"] == "unusual"
      assert by_id["bgp-s1-hijack"]["pathsense_score"] == 0.94
      assert by_id["bgp-s2-leak"]["pathsense_band"] == "unusual"
      assert by_id["bgp-s2-leak"]["pathsense_score"] == 0.62
      assert by_id["bgp-s2-leak"]["caida_leak_inference"] == "valley_free_violation"
      assert by_id["bgp-s3-typical"]["pathsense_band"] == "typical"
      assert by_id["bgp-s3-uncalibrated"]["pathsense_band"] == "uncalibrated"
      assert is_nil(by_id["bgp-s3-uncalibrated"]["pathsense_score"])
      assert by_id["bgp-s3-uncalibrated"]["pathsense_model_date"] == "20261203"
      assert by_id["bgp-s4-reference"]["pathsense_band"] == "reference"
      assert by_id["bgp-s4-reference"]["pathsense_score"] === 0.0
      assert by_id["bgp-s5-unscored"]["pathsense_band"] == "unscored"
      assert is_nil(by_id["bgp-s5-unscored"]["pathsense_score"])
      assert by_id["bgp-s5-watchlist"]["kind"] == "watchlist"
      assert is_nil(by_id["bgp-s5-watchlist"]["pathsense_band"])
      assert is_nil(by_id["bgp-s5-watchlist"]["pathsense_score"])
      assert by_id["bgp-s5-watchlist-ps"]["kind"] == "watchlist"
      assert by_id["bgp-s5-watchlist-ps"]["watchlist_id"] == "wl-edge-1"
      assert by_id["bgp-s5-watchlist-ps"]["client_label"] == "Prod Edge Prefix"
      assert by_id["bgp-s5-watchlist-ps"]["pathsense_band"] == "unusual"
      assert by_id["bgp-s5-watchlist-ps"]["pathsense_score"] == 0.72
      assert by_id["bgp-s5-watchlist-ps"]["pathsense_model_date"] == "20261203"

      assert {:ok, _json} = Jason.encode(encoded)
    end
  end
end
