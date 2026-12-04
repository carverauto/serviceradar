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

  defp parse_create_table_schema(ddl, table_name) do
    pattern =
      ~r/^CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+`?[\w.]+#{Regex.escape(table_name)}`?\s*\((.*?)\)\s*(?:PRIMARY|DUPLICATE|AGGREGATE|UNIQUE|PARTITION|DISTRIBUTED|ORDER|PROPERTIES)/is

    [_, body] = Regex.run(pattern, ddl)

    body
    |> String.split(~r/,\s*\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Map.new(&parse_column_def/1)
  end

  defp apply_alter_table_schema(schema, statements, qualified_table) do
    pattern =
      ~r/^ALTER\s+TABLE\s+`?#{Regex.escape(qualified_table)}`?\s+ADD\s+COLUMN\s+(.+?);?$/is

    Enum.reduce(statements, schema, fn stmt, acc ->
      case Regex.run(pattern, String.trim(stmt)) do
        [_, col_spec] ->
          {name, spec} = parse_column_def(col_spec)
          Map.put(acc, name, spec)

        nil ->
          acc
      end
    end)
  end

  defp parse_column_def(line) do
    cleaned = line |> String.trim() |> String.trim_trailing(",")
    [_, name, type, rest] = Regex.run(~r/^`?(\w+)`?\s+([A-Z]+(?:\(\d+\))?)(.*)$/i, cleaned)
    nullable = not Regex.match?(~r/\bNOT\s+NULL\b/i, rest)
    {name, %{type: String.upcase(type), nullable: nullable}}
  end

  defp bgp_events_fresh_schema do
    ddl =
      Schema.migrations()
      |> Enum.flat_map(& &1.statements)
      |> Enum.find(&(&1 =~ ~r/^CREATE TABLE IF NOT EXISTS serviceradar\.horizon_bgp_events\b/i))

    parse_create_table_schema(ddl, "horizon_bgp_events")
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
      fresh_schema = bgp_events_fresh_schema()

      expected_pathsense_columns = %{
        "pathsense_score" => %{type: "DOUBLE", nullable: true},
        "pathsense_band" => %{type: "VARCHAR(32)", nullable: true},
        "pathsense_model_date" => %{type: "VARCHAR(32)", nullable: true}
      }

      assert Map.take(fresh_schema, Map.keys(expected_pathsense_columns)) ==
               expected_pathsense_columns

      migration_47 = Enum.find(Schema.migrations(), &(&1.version == 47))

      assert migration_47,
             "expected StarRocks migration 0047 for horizon_bgp_events PathSense columns"

      pre_upgrade_schema = Map.drop(fresh_schema, Map.keys(expected_pathsense_columns))

      upgraded_schema =
        apply_alter_table_schema(
          pre_upgrade_schema,
          migration_47.statements,
          "serviceradar.horizon_bgp_events"
        )

      assert upgraded_schema == fresh_schema

      %{bgp_events: [projected]} =
        HorizonProjection.build_projections([
          bgp_anomaly_row("bgp-ddl-1", %{
            "pathsense_score" => 0.42,
            "pathsense_band" => "typical",
            "pathsense_model_date" => "20261203"
          })
        ])

      [encoded] = Rows.encode(:horizon_bgp_events, [projected])
      assert encoded |> Map.keys() |> Enum.sort() == fresh_schema |> Map.keys() |> Enum.sort()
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
              Integer.pow(10, 309),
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

      [direct_neg, direct_neg_zero, direct_huge_int] =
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
          },
          %{
            time: ~U[2026-12-03 16:05:00Z],
            event_id: "r3",
            kind: "hijack",
            level: "critical",
            prefix: "198.51.100.0/24",
            pathsense_score: Integer.pow(10, 309)
          }
        ])

      assert is_nil(direct_neg["pathsense_score"])
      assert direct_neg_zero["pathsense_score"] === 0.0
      assert is_nil(direct_huge_int["pathsense_score"])

      parent = self()

      load_fn = fn dataset, rows ->
        send(parent, {:loaded, dataset, rows})
        {:ok, %{loaded: length(rows)}}
      end

      assert :ok =
               HorizonProjection.project_rows(
                 [
                   bgp_anomaly_row("bgp-huge-int-batch", %{
                     "pathsense_score" => Integer.pow(10, 309),
                     "pathsense_band" => "unusual"
                   }),
                   bgp_watchlist_row("bgp-wl-huge-int-batch", %{
                     "pathsense_score" => Integer.pow(10, 309),
                     "pathsense_band" => "typical"
                   }),
                   bgp_anomaly_row("bgp-valid-sibling", %{
                     "pathsense_score" => 0.85,
                     "pathsense_band" => "unusual"
                   })
                 ],
                 starrocks_enabled: true,
                 load: load_fn,
                 publish_nats: fn _subject, _payload, _opts -> :ok end
               )

      assert_received {:loaded, :horizon_bgp_events, loaded_rows}
      by_id = Map.new(loaded_rows, &{&1.event_id, &1})
      assert Map.has_key?(by_id, "bgp-huge-int-batch")
      assert is_nil(by_id["bgp-huge-int-batch"].pathsense_score)
      assert Map.has_key?(by_id, "bgp-wl-huge-int-batch")
      assert is_nil(by_id["bgp-wl-huge-int-batch"].pathsense_score)
      assert by_id["bgp-valid-sibling"].pathsense_score == 0.85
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

      not_null_cols =
        bgp_events_fresh_schema()
        |> Enum.filter(fn {_name, spec} -> not spec.nullable end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      for encoded <- encoded_rows do
        assert is_nil(encoded["pathsense_score"])
        assert is_nil(encoded["pathsense_band"])
        assert is_nil(encoded["pathsense_model_date"])

        for col <- not_null_cols do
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
