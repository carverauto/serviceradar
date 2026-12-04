defmodule ServiceRadarWebNG.HorizonPathSenseE2ETest do
  @moduledoc """
  Clean-room opaque-box E2E tests (Tiers 1-4) for Horizon PathSense
  generic OCSF fields (`pathsense_score`, `pathsense_band`,
  `pathsense_model_date`) across `Catalog`, `Builder`, `Native.translate`,
  `SRQL.query/2`, `SRQLComponents`, `Dashboard.Plugins.Table`,
  `DashboardLive.Index.QueryResults`, `BGPLive.Index`, and `Docs.cookbook`
  (Contract D / Features F6 & F7).
  """

  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.Rows
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.HorizonProjection
  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Mcp.Docs
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNGWeb.BGPLive.Index, as: BGPLiveIndex
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Table, as: DashboardTablePlugin
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResults
  alias ServiceRadarWebNGWeb.EventLive.Show, as: EventLiveShow
  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQLComponents

  @moduletag :db_free

  @horizon_events_scope %{permissions: MapSet.new(["observability.events.view"])}
  @horizon_traces_scope %{permissions: MapSet.new(["observability.traces.view"])}

  defp ocsf_row(payload) do
    Events.parse_message(%{data: Jason.encode!(payload), metadata: %{subject: "events.ocsf.processed"}})
  end

  defp bgp_anomaly_row(id, overrides \\ %{}, time \\ "2026-12-03T16:05:00Z") do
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
        overrides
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

  defp bgp_watchlist_row(id, overrides \\ %{}, time \\ "2026-12-03T16:10:00Z") do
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
        overrides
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

  defp postgrex_result(columns, rows) do
    %Postgrex.Result{
      command: :select,
      columns: columns,
      rows: rows,
      num_rows: length(rows),
      connection_id: 0,
      messages: []
    }
  end

  defp badge_classes_for(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("span.sr-ui-badge")
    |> Enum.map(fn el ->
      class_attr = el |> LazyHTML.attribute("class") |> List.first() || ""
      text = el |> LazyHTML.text() |> String.trim()
      {text, String.split(class_attr)}
    end)
  end

  defp translate_starrocks!(query) do
    assert {:ok, json} = Native.translate(query, nil, nil, nil, "starrocks"),
           "expected StarRocks translation to accept #{inspect(query)}"

    Jason.decode!(json)
  end

  defp extract_select_columns(sql) do
    assert [_, cols_str] = Regex.run(~r/^SELECT\s+(.*?)\s+FROM\s+/i, sql)

    cols_str
    |> String.split(",")
    |> Enum.map(fn col -> col |> String.trim() |> String.trim("`") end)
    |> Enum.sort()
  end

  defp table_header_names(html, table_selector \\ "table") do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{table_selector} thead th")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  # ----------------------------------------------------------------------------
  # Tier 1 — Feature F6 (Catalog & StarRocks Execution) & Feature F7 (UI)
  # ----------------------------------------------------------------------------

  describe "Tier 1 — Catalog, StarRocks execution, and UI rendering" do
    test "F6-T1-05: Catalog.entity and Catalog.structured expose PathSense fields on horizon_bgp" do
      entity = Catalog.entity("horizon_bgp")
      assert "pathsense_score" in entity.filter_fields
      assert "pathsense_band" in entity.filter_fields
      assert "pathsense_model_date" in entity.filter_fields
      assert "pathsense_score" in Map.get(entity, :numeric_fields, [])

      exact = Catalog.exact_fields(entity)
      assert "pathsense_band" in exact
      assert "pathsense_model_date" in exact

      structured = Catalog.structured()["entities"]["horizon_bgp"]
      assert "pathsense_score" in structured["fields"]["filter"]
      assert "pathsense_band" in structured["fields"]["filter"]
      assert "pathsense_model_date" in structured["fields"]["filter"]
      assert "pathsense_score" in structured["fields"]["numeric"]
    end

    test "F6-T1-06: SRQL.query executes PathSense filter query with StarRocks and enforces RBAC" do
      prev = Application.get_env(:serviceradar_core, StarRocks)

      on_exit(fn ->
        if prev == nil do
          Application.delete_env(:serviceradar_core, StarRocks)
        else
          Application.put_env(:serviceradar_core, StarRocks, prev)
        end
      end)

      parent = self()

      mysql = fn sql ->
        send(parent, {:starrocks_query, sql})

        {:ok,
         postgrex_result(
           [
             "event_id",
             "kind",
             "prefix",
             "pathsense_score",
             "pathsense_band",
             "pathsense_model_date"
           ],
           [["bgp-ps-900", "hijack", "198.51.100.0/24", 0.91, "unusual", "20261203"]]
         )}
      end

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        (prev || [])
        |> Keyword.put(:enabled, true)
        |> Keyword.put(:cutover_datasets, [])
        |> Keyword.put(:mysql, mysql)
      )

      query =
        "in:horizon_bgp pathsense_band:unusual pathsense_score:>=0.5 time:last_24h limit:10"

      assert {:error, :forbidden} = SRQL.query(query, %{scope: @horizon_traces_scope})

      assert {:ok, %{"results" => [row], "viz" => viz, "error" => nil}} =
               SRQL.query(query, %{scope: @horizon_events_scope})

      assert row["pathsense_band"] == "unusual"
      assert row["pathsense_score"] == 0.91
      assert row["pathsense_model_date"] == "20261203"
      assert is_map(viz) and viz["columns"] != []

      assert_received {:starrocks_query, sql}
      assert sql =~ "FROM serviceradar.horizon_bgp_events"
      assert sql =~ "`pathsense_band` = 'unusual'"
      assert sql =~ "`pathsense_score` >= 0.5"
    end

    test "F7-T1-01: SRQLComponents renders semantic ui_badge pills for unusual, typical, and reference" do
      html =
        render_component(&SRQLComponents.srql_results_table/1,
          id: "ps-bands",
          timezone: "Etc/UTC",
          columns: ["event_id", "pathsense_band"],
          rows: [
            %{"event_id" => "e1", "pathsense_band" => "unusual"},
            %{"event_id" => "e2", "pathsense_band" => "typical"},
            %{"event_id" => "e3", "pathsense_band" => "reference"}
          ]
        )

      badges = html |> badge_classes_for() |> Map.new()

      assert Map.has_key?(badges, "unusual")
      assert Map.has_key?(badges, "typical")
      assert Map.has_key?(badges, "reference")

      unusual_classes = badges["unusual"]
      typical_classes = badges["typical"]
      reference_classes = badges["reference"]

      assert Enum.any?(unusual_classes, &(&1 in ["sr-ui-badge-warning", "sr-ui-badge-error"]))

      assert Enum.any?(
               typical_classes,
               &(&1 in [
                   "sr-ui-badge-info",
                   "sr-ui-badge-outline",
                   "sr-ui-badge-ghost",
                   "sr-ui-badge-success",
                   "sr-ui-badge-primary"
                 ])
             )

      refute Enum.any?(typical_classes, &(&1 in ["sr-ui-badge-warning", "sr-ui-badge-error"]))

      assert Enum.any?(
               reference_classes,
               &(&1 in ["sr-ui-badge-success", "sr-ui-badge-outline", "sr-ui-badge-info", "sr-ui-badge-ghost"])
             )

      refute Enum.any?(reference_classes, &(&1 in ["sr-ui-badge-warning", "sr-ui-badge-error"]))
      assert typical_classes != unusual_classes
      assert reference_classes != unusual_classes
    end

    test "F7-T1-02: SRQLComponents formats pathsense_score and pathsense_model_date cleanly" do
      html =
        render_component(&SRQLComponents.srql_results_table/1,
          id: "ps-score-date",
          timezone: "Etc/UTC",
          columns: ["pathsense_score", "pathsense_model_date"],
          rows: [%{"pathsense_score" => 0.875, "pathsense_model_date" => "20261203"}]
        )

      assert html =~ "0.875"
      assert html =~ "20261203"
      refute html =~ ~s(phx-hook="UserTime")
    end

    test "F7-T1-05: Dashboard QueryResults and Table plugin render all 15 horizon_bgp PathSense columns in canonical order" do
      %{bgp_events: [projected]} =
        HorizonProjection.build_projections([
          bgp_anomaly_row("bgp-t1-05", %{
            "pathsense_band" => "unusual",
            "pathsense_score" => 0.94,
            "pathsense_model_date" => "20261203"
          })
        ])

      rows = Rows.encode(:horizon_bgp_events, [projected])
      assert map_size(hd(rows)) == 15

      %{"viz" => viz} = translate_starrocks!("in:horizon_bgp limit:10")
      expected_cols = Enum.map(viz["columns"], & &1["name"])
      assert length(expected_cols) == 15
      assert Enum.at(expected_cols, 11) == "pathsense_score"
      assert Enum.at(expected_cols, 12) == "pathsense_band"
      assert Enum.at(expected_cols, 13) == "pathsense_model_date"

      qr_html =
        render_component(&QueryResults.render/1,
          rows: rows,
          srql: %{error: nil, pagination: %{}, viz: viz, query: "in:horizon_bgp limit:10"},
          limit: 10,
          current_page: 1,
          timezone: "Etc/UTC"
        )

      assert table_header_names(qr_html, "#dashboard-query-table") == expected_cols
      assert qr_html =~ "198.51.100.0/24"
      assert qr_html =~ "unusual"
      assert qr_html =~ "0.94"
      assert qr_html =~ "20261203"
      assert qr_html =~ "sr-ui-badge"

      {:ok, panel_assigns} =
        DashboardTablePlugin.build(%{
          "results" => rows,
          "viz" => viz
        })

      assert panel_assigns.columns == expected_cols

      plugin_html =
        render_component(DashboardTablePlugin,
          id: "bgp-ps-plugin",
          panel_assigns: Map.put(panel_assigns, :timezone, "Etc/UTC")
        )

      assert table_header_names(plugin_html, "#panel-bgp-ps-plugin-table") == expected_cols
      assert plugin_html =~ "pathsense_band"
      assert plugin_html =~ "pathsense_score"
      assert plugin_html =~ "pathsense_model_date"
      assert plugin_html =~ "unusual"
      assert plugin_html =~ "0.94"
      assert plugin_html =~ "20261203"
    end

    test "F7-T1-06: BGPLive.Index gates and links #bgp-horizon-events-link to translatable horizon_bgp query" do
      prev = Application.get_env(:serviceradar_core, StarRocks)

      on_exit(fn ->
        if prev == nil do
          Application.delete_env(:serviceradar_core, StarRocks)
        else
          Application.put_env(:serviceradar_core, StarRocks, prev)
        end
      end)

      base_assigns = [
        flash: %{},
        srql: %{enabled: false, page_path: "/observability/bgp"},
        bgp_live?: false,
        has_data: false,
        time_range: "last_1h",
        source_protocol: nil,
        selected_as: nil,
        selected_community: nil,
        data_sources: [],
        traffic_timeseries: %{series: [], data: []},
        traffic_data: [],
        max_bytes: 1,
        communities: [],
        path_diversity: %{unique_paths: 0, avg_path_length: 0.0, hop_distribution: %{}},
        topology: [],
        as_path_details: [],
        prefix_analysis: []
      ]

      user = %{email: "operator@example.com", role: :operator, timezone: "Etc/UTC"}

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev || [], :enabled, false)
      )

      disabled_html =
        render_component(
          &BGPLiveIndex.render/1,
          Keyword.put(base_assigns, :current_scope, %Scope{
            user: user,
            permissions: MapSet.new(["observability.events.view"])
          })
        )

      assert disabled_html =~ "BGP Routing"
      refute disabled_html =~ "bgp-horizon-events-link"

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev || [], :enabled, true)
      )

      unauthorized_html =
        render_component(
          &BGPLiveIndex.render/1,
          Keyword.put(base_assigns, :current_scope, %Scope{
            user: user,
            permissions: MapSet.new(["observability.traces.view"])
          })
        )

      refute unauthorized_html =~ "bgp-horizon-events-link"

      enabled_html =
        render_component(
          &BGPLiveIndex.render/1,
          Keyword.put(base_assigns, :current_scope, %Scope{
            user: user,
            permissions: MapSet.new(["observability.events.view"])
          })
        )

      assert enabled_html =~ "BGP Routing"

      [link] =
        enabled_html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#bgp-horizon-events-link")
        |> Enum.to_list()

      href = link |> LazyHTML.attribute("href") |> List.first()
      assert is_binary(href)
      assert String.starts_with?(href, "/dashboard?q=in%3Ahorizon_bgp")

      %{"q" => target_query} = URI.decode_query(URI.parse(href).query)
      assert target_query == "in:horizon_bgp time:last_24h sort:time:desc"

      %{"sql" => sql} = translate_starrocks!(target_query)
      assert sql =~ "FROM serviceradar.horizon_bgp_events"
    end
  end

  # ----------------------------------------------------------------------------
  # Tier 2 — Feature F7 Boundary & Defensive UI Cases
  # ----------------------------------------------------------------------------

  describe "Tier 2 — SRQLComponents PathSense boundary & escaping checks" do
    test "F7-T2-01: nil and empty pathsense_band do not render an empty badge pill" do
      for empty_val <- [nil, ""] do
        html =
          render_component(&SRQLComponents.srql_cell/1,
            id: "ps-empty-band",
            col: "pathsense_band",
            value: empty_val,
            timezone: "Etc/UTC"
          )

        assert badge_classes_for(html) == []
        assert Enum.empty?(LazyHTML.query(LazyHTML.from_fragment(html), "span.sr-ui-badge"))
      end
    end

    test "F7-T2-02: uncalibrated, unscored, and unknown band variants render safely without alert tone" do
      for variant <- ["uncalibrated", "unscored"] do
        html =
          render_component(&SRQLComponents.srql_cell/1,
            id: "ps-variant-#{variant}",
            col: "pathsense_band",
            value: variant,
            timezone: "Etc/UTC"
          )

        assert [{^variant, classes}] = badge_classes_for(html)
        assert Enum.any?(classes, &(&1 in ["sr-ui-badge-ghost", "sr-ui-badge-outline"]))
        refute Enum.any?(classes, &(&1 in ["sr-ui-badge-warning", "sr-ui-badge-error"]))
      end

      unknown_html =
        render_component(&SRQLComponents.srql_cell/1,
          id: "ps-variant-provisional",
          col: "pathsense_band",
          value: "provisional",
          timezone: "Etc/UTC"
        )

      assert is_binary(unknown_html)
      assert String.trim(LazyHTML.text(LazyHTML.from_fragment(unknown_html))) == "provisional"

      case badge_classes_for(unknown_html) do
        [] ->
          :ok

        [{"provisional", classes}] ->
          assert Enum.any?(classes, &(&1 in ["sr-ui-badge-ghost", "sr-ui-badge-outline"]))
          refute Enum.any?(classes, &(&1 in ["sr-ui-badge-warning", "sr-ui-badge-error"]))
      end
    end

    test "F7-T2-03: pathsense_score 0.0 renders 0/0.0 while nil renders empty" do
      zero_html =
        render_component(&SRQLComponents.srql_cell/1,
          id: "ps-score-zero",
          col: "pathsense_score",
          value: 0.0,
          timezone: "Etc/UTC"
        )

      assert zero_html =~ "0"
      refute String.trim(LazyHTML.text(LazyHTML.from_fragment(zero_html))) == ""

      nil_html =
        render_component(&SRQLComponents.srql_cell/1,
          id: "ps-score-nil",
          col: "pathsense_score",
          value: nil,
          timezone: "Etc/UTC"
        )

      assert String.trim(LazyHTML.text(LazyHTML.from_fragment(nil_html))) == ""
    end

    test "F7-T2-04: malformed pathsense_score values render safely without raising or badging" do
      empty_html =
        render_component(&SRQLComponents.srql_cell/1,
          id: "ps-score-empty",
          col: "pathsense_score",
          value: "",
          timezone: "Etc/UTC"
        )

      assert String.trim(LazyHTML.text(LazyHTML.from_fragment(empty_html))) == ""
      assert badge_classes_for(empty_html) == []
      refute empty_html =~ ~s(phx-hook="UserTime")
      refute empty_html =~ "undefined"

      for {bad_val, allowed_texts} <- [
            {"NaN", ["", "—"]},
            {"Infinity", ["", "—"]},
            {"-Infinity", ["", "—"]},
            {-0.01, ["", "—"]},
            {-0.5, ["", "—"]},
            {"-0.5", ["", "—"]},
            {-1.0e-5, ["", "—"]},
            {"-1.0e-5", ["", "—"]}
          ] do
        html =
          render_component(&SRQLComponents.srql_cell/1,
            id: "ps-score-bad",
            col: "pathsense_score",
            value: bad_val,
            timezone: "Etc/UTC"
          )

        assert badge_classes_for(html) == []
        refute html =~ ~s(phx-hook="UserTime")
        refute html =~ "undefined"
        refute html =~ "NaN"
        refute html =~ "Infinity"
        refute html =~ "-0"
        text = html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()
        assert text in allowed_texts
      end

      for signed_zero <- [-0.0, "-0.0"] do
        html =
          render_component(&SRQLComponents.srql_cell/1,
            id: "ps-score-neg-zero",
            col: "pathsense_score",
            value: signed_zero,
            timezone: "Etc/UTC"
          )

        doc = LazyHTML.from_fragment(html)
        assert String.trim(LazyHTML.text(doc)) == "0"
        refute html =~ "-0"
        assert [_span] = doc |> LazyHTML.query("span[title='0.0']") |> Enum.to_list()
      end

      general_sub_epsilon =
        render_component(&SRQLComponents.srql_cell/1,
          id: "rtt-sub-epsilon",
          col: "avg_rtt_ms",
          value: -1.0e-5,
          timezone: "Etc/UTC"
        )

      assert String.trim(LazyHTML.text(LazyHTML.from_fragment(general_sub_epsilon))) == "0"
      refute general_sub_epsilon =~ ">-0<"
    end

    test "F7-T2-05: XSS and HTML-injection payloads in PathSense fields are escaped" do
      xss_band = "<script>alert(1)</script>"
      xss_date = "20261203\" onclick=\"alert(1)"

      html =
        render_component(&SRQLComponents.srql_results_table/1,
          id: "ps-xss",
          timezone: "Etc/UTC",
          columns: ["pathsense_band", "pathsense_model_date"],
          rows: [%{"pathsense_band" => xss_band, "pathsense_model_date" => xss_date}]
        )

      refute html =~ "<script>alert(1)</script>"
      refute html =~ "onclick=\"alert(1)"
      assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    end
  end

  # ----------------------------------------------------------------------------
  # Tier 3 — Cross-Feature Pairwise Integration (Contract D)
  # ----------------------------------------------------------------------------

  describe "Tier 3 — Cross-feature pairwise parity across Projection, SRQL, Catalog, and UI" do
    test "T3-01: HorizonProjection -> Rows.encode columns match Rust BGP_SPEC SELECT columns" do
      %{bgp_events: [projected]} =
        HorizonProjection.build_projections([
          bgp_anomaly_row("bgp-t3-1", %{
            "pathsense_score" => 0.55,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          })
        ])

      [encoded] = Rows.encode(:horizon_bgp_events, [projected])
      encoded_cols = encoded |> Map.keys() |> Enum.sort()

      %{"sql" => sql} = translate_starrocks!("in:horizon_bgp limit:1")
      select_cols = extract_select_columns(sql)

      assert encoded_cols == select_cols
      assert "pathsense_score" in select_cols
      assert "pathsense_band" in select_cols
      assert "pathsense_model_date" in select_cols
    end

    test "T3-02: Catalog <-> Native.translate <-> Builder round-trip & projector enum parity" do
      bgp_meta = Catalog.structured()["entities"]["horizon_bgp"]
      filter_fields = bgp_meta["fields"]["filter"]
      numeric_fields = bgp_meta["fields"]["numeric"]

      for field <- ["pathsense_score", "pathsense_band", "pathsense_model_date"] do
        assert field in filter_fields
      end

      assert "pathsense_score" in numeric_fields

      for field <- filter_fields do
        query =
          if field in numeric_fields do
            "in:horizon_bgp #{field}:>=0 limit:5"
          else
            "in:horizon_bgp #{field}:sample limit:5"
          end

        %{"sql" => sql} = translate_starrocks!(query)
        assert sql =~ "`#{field}`"
      end

      round_trip_query =
        "in:horizon_bgp time:last_24h pathsense_band:unusual pathsense_score:>=0.5 sort:time:desc limit:25"

      assert {:ok, state} = Builder.parse(round_trip_query)
      rebuilt = Builder.build(state)
      %{"sql" => rebuilt_sql} = translate_starrocks!(rebuilt)
      assert rebuilt_sql =~ "`pathsense_band` = 'unusual'"
      assert rebuilt_sql =~ "`pathsense_score` >= 0.5"

      score_sorted = Builder.update(state, %{"sort_field" => "pathsense_score"})
      assert score_sorted["sort_field"] == "pathsense_score"
      %{"sql" => score_sorted_sql} = translate_starrocks!(Builder.build(score_sorted))
      assert score_sorted_sql =~ "ORDER BY `pathsense_score`"

      invalid_sorted = Builder.update(state, %{"sort_field" => "pathsense_band"})
      assert invalid_sorted["sort_field"] == "time"

      # Nullable PathSense fields on minimal OCSF events must not break Catalog enums contract.
      %{bgp_events: [minimal]} = HorizonProjection.build_projections([bgp_anomaly_row("bgp-min-1")])
      string_row = Map.new(minimal, fn {k, v} -> {Atom.to_string(k), v} end)

      for {enum_field, allowed} <- Map.get(bgp_meta, "enums", %{}) do
        val = string_row |> Map.fetch!(enum_field) |> to_string()
        assert val in allowed
      end
    end

    test "T3-03: viz::horizon::bgp_events columns drive SRQLComponents, QueryResults, and DashboardTablePlugin without truncation" do
      %{"viz" => %{"columns" => viz_cols} = viz} =
        translate_starrocks!("in:horizon_bgp pathsense_band:unusual limit:10")

      col_names = Enum.map(viz_cols, & &1["name"])
      assert length(col_names) == 15
      assert Enum.at(col_names, 11) == "pathsense_score"
      assert Enum.at(col_names, 12) == "pathsense_band"
      assert Enum.at(col_names, 13) == "pathsense_model_date"

      %{bgp_events: [projected]} =
        HorizonProjection.build_projections([
          bgp_anomaly_row("bgp-t3-3", %{
            "pathsense_score" => 0.875,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          })
        ])

      [encoded] = Rows.encode(:horizon_bgp_events, [projected])
      assert map_size(encoded) == 15

      html =
        render_component(&SRQLComponents.srql_results_table/1,
          id: "t3-viz-table",
          timezone: "America/Chicago",
          columns: col_names,
          rows: [encoded]
        )

      assert table_header_names(html, "#t3-viz-table") == col_names
      assert html =~ ~s(phx-hook="UserTime")
      assert html =~ "unusual"
      assert html =~ "0.875"
      assert html =~ "20261203"
      assert html =~ "sr-ui-badge"

      qr_html =
        render_component(&QueryResults.render/1,
          rows: [encoded],
          srql: %{
            error: nil,
            pagination: %{},
            viz: viz,
            query: "in:horizon_bgp pathsense_band:unusual limit:10"
          },
          limit: 10,
          current_page: 1,
          timezone: "America/Chicago"
        )

      assert table_header_names(qr_html, "#dashboard-query-table") == col_names
      assert qr_html =~ "unusual"
      assert qr_html =~ "0.875"
      assert qr_html =~ "20261203"

      {:ok, panel_assigns} = DashboardTablePlugin.build(%{"results" => [encoded], "viz" => viz})
      assert panel_assigns.columns == col_names

      plugin_html =
        render_component(DashboardTablePlugin,
          id: "t3-plugin-table",
          panel_assigns: Map.put(panel_assigns, :timezone, "America/Chicago")
        )

      assert table_header_names(plugin_html, "#panel-t3-plugin-table-table") == col_names
      assert plugin_html =~ "unusual"
      assert plugin_html =~ "0.875"
      assert plugin_html =~ "20261203"
    end

    test "T3-04: SRQL cookbook documents horizon_bgp PathSense fields and recipes translate" do
      cookbook = Docs.cookbook()
      assert cookbook =~ "pathsense_score"
      assert cookbook =~ "pathsense_band"
      assert cookbook =~ "pathsense_model_date"

      [_before, horizon_section] =
        String.split(cookbook, "## Horizon Internet Weather, BGP, Zombies, and Multipath Paths", parts: 2)

      [section_body | _rest] = String.split(horizon_section, "\n## ", parts: 2)
      assert section_body =~ "pathsense_score"
      assert section_body =~ "pathsense_band"
      assert section_body =~ "pathsense_model_date"

      bgp_recipes =
        ~r/```[^\n]*\n(.*?)\n```/s
        |> Regex.scan(section_body, capture: :all_but_first)
        |> List.flatten()
        |> Enum.flat_map(&String.split(&1, "\n", trim: true))
        |> Enum.map(&String.trim/1)
        |> Enum.filter(&String.starts_with?(&1, "in:horizon_bgp"))
        |> Enum.map(&String.replace(&1, "<watchlist-id>", "wl-sample-1"))

      assert Enum.any?(bgp_recipes, &String.contains?(&1, "pathsense_"))

      for recipe <- bgp_recipes do
        %{"sql" => sql} = translate_starrocks!(recipe)
        assert sql =~ "FROM serviceradar.horizon_bgp_events"
      end
    end
  end

  # ----------------------------------------------------------------------------
  # Tier 4 — End-to-End Real-World Scenarios
  # ----------------------------------------------------------------------------

  describe "Tier 4 — End-to-end OSS PathSense scenarios" do
    test "renders hijack, route leak, typical, uncalibrated, reference 0.0, unscored, and watchlist scenarios end-to-end" do
      ocsf_events = [
        bgp_anomaly_row("bgp-e2e-hijack", %{
          "kind" => "hijack",
          "level" => "critical",
          "pathsense_score" => 0.94,
          "pathsense_band" => "unusual",
          "pathsense_model_date" => "20261203"
        }),
        bgp_anomaly_row("bgp-e2e-leak", %{
          "kind" => "route_leak",
          "level" => "warning",
          "caida_leak_inference" => "valley_free_violation",
          "pathsense_score" => 0.62,
          "pathsense_band" => "unusual",
          "pathsense_model_date" => "20261203"
        }),
        bgp_watchlist_row("bgp-e2e-watchlist", %{
          "watchlist_id" => "wl-edge-1",
          "label" => "Prod Edge Prefix",
          "pathsense_score" => 0.72,
          "pathsense_band" => "unusual",
          "pathsense_model_date" => "20261203"
        }),
        bgp_anomaly_row("bgp-e2e-typical", %{
          "kind" => "origin_change",
          "level" => "warning",
          "pathsense_score" => 0.18,
          "pathsense_band" => "typical",
          "pathsense_model_date" => "20261203"
        }),
        bgp_anomaly_row("bgp-e2e-ref", %{
          "kind" => "flap",
          "level" => "info",
          "pathsense_score" => 0.0,
          "pathsense_band" => "reference",
          "pathsense_model_date" => "20261203"
        }),
        bgp_anomaly_row("bgp-e2e-uncalibrated", %{
          "kind" => "origin_change",
          "level" => "info",
          "pathsense_score" => nil,
          "pathsense_band" => "uncalibrated",
          "pathsense_model_date" => "20261203"
        }),
        bgp_anomaly_row("bgp-e2e-unscored", %{
          "kind" => "withdrawal",
          "level" => "info",
          "as_path" => [],
          "pathsense_score" => nil,
          "pathsense_band" => "unscored",
          "pathsense_model_date" => "20261203"
        })
      ]

      %{bgp_events: projected} = HorizonProjection.build_projections(ocsf_events)
      encoded_rows = Rows.encode(:horizon_bgp_events, projected)

      ref_encoded = Enum.find(encoded_rows, &(&1["event_id"] == "bgp-e2e-ref"))
      assert ref_encoded["pathsense_score"] === 0.0
      assert ref_encoded["pathsense_band"] == "reference"

      %{"viz" => %{"columns" => viz_cols}} =
        translate_starrocks!("in:horizon_bgp time:last_24h sort:pathsense_score:desc limit:25")

      columns = Enum.map(viz_cols, & &1["name"])

      html =
        render_component(&SRQLComponents.srql_results_table/1,
          id: "t4-e2e-scenarios",
          timezone: "Etc/UTC",
          columns: columns,
          rows: encoded_rows
        )

      badges = html |> badge_classes_for() |> Enum.map(&elem(&1, 0))
      assert "unusual" in badges
      assert "typical" in badges
      assert "reference" in badges
      assert "uncalibrated" in badges
      assert "unscored" in badges
      assert html =~ "0.94"
      assert html =~ "0.72"
      assert html =~ "0.62"
      assert html =~ "0.18"
      assert html =~ "wl-edge-1"
      assert html =~ "20261203"

      ref_row =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("tbody tr")
        |> Enum.find(&(LazyHTML.text(&1) =~ "bgp-e2e-ref"))

      assert ref_row
      [zero_score_span] = ref_row |> LazyHTML.query("span[title='0.0']") |> Enum.to_list()
      assert zero_score_span |> LazyHTML.text() |> String.trim() == "0"
    end

    test "S5: multi-event SRQL.query -> QueryResults -> EventLive.Show drilldown across PathSense scenarios" do
      prev = Application.get_env(:serviceradar_core, StarRocks)

      on_exit(fn ->
        if prev == nil do
          Application.delete_env(:serviceradar_core, StarRocks)
        else
          Application.put_env(:serviceradar_core, StarRocks, prev)
        end
      end)

      ocsf_events = [
        bgp_anomaly_row(
          "bgp-s5-hijack",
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
        bgp_watchlist_row(
          "bgp-s5-watchlist",
          %{
            "watchlist_id" => "wl-edge-1",
            "label" => "Prod Edge Prefix",
            "pathsense_score" => 0.72,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:02:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s5-leak",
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
          "2026-12-03T16:03:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s5-typical",
          %{
            "kind" => "origin_change",
            "level" => "warning",
            "covering_prefix" => "192.0.2.0/24",
            "origin_asn" => 64_514,
            "pathsense_score" => 0.18,
            "pathsense_band" => "typical",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:04:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s5-ref",
          %{
            "kind" => "flap",
            "level" => "info",
            "covering_prefix" => "198.51.100.0/24",
            "origin_asn" => 64_515,
            "pathsense_score" => 0.0,
            "pathsense_band" => "reference",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:05:00Z"
        ),
        bgp_anomaly_row(
          "bgp-s5-uncalibrated",
          %{
            "kind" => "origin_change",
            "level" => "info",
            "covering_prefix" => "192.0.2.0/24",
            "origin_asn" => 64_517,
            "pathsense_score" => nil,
            "pathsense_band" => "uncalibrated",
            "pathsense_model_date" => "20261203"
          },
          "2026-12-03T16:06:00Z"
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
          "2026-12-03T16:07:00Z"
        )
      ]

      %{bgp_events: projected} = HorizonProjection.build_projections(ocsf_events)
      encoded_rows = Rows.encode(:horizon_bgp_events, projected)

      query =
        "in:horizon_bgp kind:(hijack,route_leak,origin_change,flap,withdrawal,watchlist) time:last_24h sort:pathsense_score:desc limit:25"

      %{"viz" => %{"columns" => viz_cols}} = translate_starrocks!(query)
      columns = Enum.map(viz_cols, & &1["name"])
      assert length(columns) == 15

      parent = self()

      mysql = fn sql ->
        send(parent, {:starrocks_s5_sql, sql})

        table_rows =
          Enum.map(encoded_rows, fn row ->
            Enum.map(columns, fn
              "raw_data" -> Jason.encode!(row["raw_data"])
              col -> Map.fetch!(row, col)
            end)
          end)

        {:ok, postgrex_result(columns, table_rows)}
      end

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        (prev || [])
        |> Keyword.put(:enabled, true)
        |> Keyword.put(:cutover_datasets, [])
        |> Keyword.put(:mysql, mysql)
      )

      assert {:ok, %{"results" => results, "viz" => viz, "pagination" => pagination, "error" => nil}} =
               SRQL.query(query, %{scope: @horizon_events_scope})

      assert_received {:starrocks_s5_sql, sql}
      assert sql =~ "`kind` IN ('hijack', 'route_leak', 'origin_change', 'flap', 'withdrawal', 'watchlist')"
      assert sql =~ "ORDER BY `pathsense_score` DESC"
      assert length(results) == 7

      qr_html =
        render_component(&QueryResults.render/1,
          rows: results,
          srql: %{error: nil, pagination: pagination, viz: viz, query: query},
          limit: 25,
          current_page: 1,
          timezone: "Etc/UTC"
        )

      assert table_header_names(qr_html, "#dashboard-query-table") == columns

      badges = qr_html |> badge_classes_for() |> Enum.map(&elem(&1, 0))

      for band <- ["unusual", "typical", "reference", "uncalibrated", "unscored"] do
        assert band in badges
      end

      assert qr_html =~ "wl-edge-1"
      assert qr_html =~ "valley_free_violation"
      assert qr_html =~ "0.72"

      ref_row =
        qr_html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#dashboard-query-table tbody tr")
        |> Enum.find(&(LazyHTML.text(&1) =~ "bgp-s5-ref"))

      assert ref_row
      [zero_score_span] = ref_row |> LazyHTML.query("span[title='0.0']") |> Enum.to_list()
      assert zero_score_span |> LazyHTML.text() |> String.trim() == "0"

      by_id = Map.new(results, &{&1["event_id"], &1})

      render_drilldown = fn event_id ->
        row = Map.fetch!(by_id, event_id)
        log_name = if row["kind"] == "watchlist", do: "horizon.bgp_watchlist", else: "horizon.bgp_anomaly"

        render_component(&EventLiveShow.horizon_bgp_summary/1,
          event: %{
            "log_name" => log_name,
            "severity" => row["level"],
            "raw_data" => row["raw_data"]
          }
        )
      end

      leak_html = render_drilldown.("bgp-s5-leak")
      assert leak_html =~ "Horizon PathSense"
      assert leak_html =~ "valley_free_violation"
      assert leak_html =~ "0.62"
      assert leak_html =~ "unusual"

      watchlist_html = render_drilldown.("bgp-s5-watchlist")
      assert watchlist_html =~ "Horizon PathSense"
      assert watchlist_html =~ "wl-edge-1"
      assert watchlist_html =~ "Prod Edge Prefix"
      assert watchlist_html =~ "0.72"
      assert watchlist_html =~ "unusual"

      ref_html = render_drilldown.("bgp-s5-ref")
      assert ref_html =~ "Horizon PathSense"
      assert ref_html =~ "reference"
      assert ref_html =~ ~r/<span[^>]*title="0"[^>]*>\s*0\s*<\/span>/

      uncalibrated_html = render_drilldown.("bgp-s5-uncalibrated")
      assert uncalibrated_html =~ "Horizon PathSense"
      assert uncalibrated_html =~ "uncalibrated"
      assert uncalibrated_html =~ "—"

      unscored_html = render_drilldown.("bgp-s5-unscored")
      assert unscored_html =~ "Horizon PathSense"
      assert unscored_html =~ "unscored"
      assert unscored_html =~ "—"
    end
  end

  describe "Tier 5 — Adversarial SRQL Builder & StarRocks Round-Trip Hardening" do
    test "BUG-O4: Builder.parse and Native.translate reject negated range filters" do
      for query <- [
            "in:horizon_bgp !pathsense_score:>0.5",
            "in:horizon_bgp !pathsense_score:>=0.5",
            "in:horizon_bgp !pathsense_score:<0.5",
            "in:horizon_bgp !pathsense_score:<=0.5",
            "in:horizon_bgp !pathsense_score:(>0.5)",
            "in:horizon_bgp !pathsense_score:(>=0.5)",
            "in:horizon_bgp !pathsense_score:(<0.5)",
            "in:horizon_bgp !pathsense_score:(<=0.5)",
            "in:horizon_bgp !pathsense_score:(0.5,>0.8)"
          ] do
        assert {:error, :invalid_filter} = Builder.parse(query)
        assert {:error, _reason} = Native.translate(query, nil, nil, nil, "starrocks")
      end
    end

    test "BUG-O5: Builder.build does not merge multiple pathsense_score filters into unsupported list syntax" do
      base = Builder.default_state("horizon_bgp", 25)

      eq_state =
        Map.put(base, "filters", [
          %{"field" => "pathsense_score", "op" => "equals", "value" => "0.5"},
          %{"field" => "pathsense_score", "op" => "equals", "value" => "0.8"},
          %{"field" => "pathsense_band", "op" => "equals", "value" => "unusual"},
          %{"field" => "pathsense_band", "op" => "equals", "value" => "typical"}
        ])

      eq_query = Builder.build(eq_state)
      assert eq_query =~ "pathsense_score:0.5"
      assert eq_query =~ "pathsense_score:0.8"
      assert eq_query =~ "pathsense_band:(unusual,typical)"
      refute eq_query =~ "pathsense_score:("

      %{"sql" => eq_sql} = translate_starrocks!(eq_query)
      assert eq_sql =~ "`pathsense_score` = 0.5"
      assert eq_sql =~ "`pathsense_score` = 0.8"
      assert eq_sql =~ "`pathsense_band` IN ('unusual', 'typical')"
      assert {:ok, _reparsed} = Builder.parse(eq_query)

      neq_state =
        Map.put(base, "filters", [
          %{"field" => "pathsense_score", "op" => "not_equals", "value" => "0.5"},
          %{"field" => "pathsense_score", "op" => "not_equals", "value" => "0.8"}
        ])

      neq_query = Builder.build(neq_state)
      assert neq_query =~ "!pathsense_score:0.5"
      assert neq_query =~ "!pathsense_score:0.8"
      refute neq_query =~ "!pathsense_score:("

      %{"sql" => neq_sql} = translate_starrocks!(neq_query)
      assert neq_sql =~ "(`pathsense_score` IS NULL OR `pathsense_score` <> 0.5)"
      assert neq_sql =~ "(`pathsense_score` IS NULL OR `pathsense_score` <> 0.8)"
      assert {:ok, _reparsed} = Builder.parse(neq_query)
    end
  end
end
