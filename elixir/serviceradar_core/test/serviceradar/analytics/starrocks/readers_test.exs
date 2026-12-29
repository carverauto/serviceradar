defmodule ServiceRadar.Analytics.StarRocks.ReadersTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.Readers

  @moduletag :db_free

  test "entity extraction ignores in: text inside quoted and bracketed values" do
    assert Readers.entity_for_query(~s(in:devices name:"synthetic in:logs value" limit:1)) ==
             "devices"

    assert Readers.entity_for_query("in:devices labels:[synthetic in:logs] limit:1") == "devices"
  end

  # A quote and a combining mark after it are one grapheme but two characters to
  # the compiler.
  test "a combining mark after a quote does not end the quoted value" do
    query = ~s(in:logs message:"\u0301 in:devices context:resource x")

    assert Readers.entity_for_query(query) == "logs"
    refute Readers.query_key?(query, "context")
    assert Readers.entity_for_query(~s(in:"\u0301devices")) == "\u0301devices"
  end

  test "query_key? matches top-level keys case-insensitively and ignores quoted literals" do
    assert Readers.query_key?("in:dashboards context:resource", "context")
    assert Readers.query_key?("in:dashboards Context:Resource", "context")
    refute Readers.query_key?(~s(in:dashboards title:"ZZC context:resource"), "context")
    refute Readers.query_key?("in:dashboards labels:[ZZC context:resource]", "context")
    refute Readers.query_key?("in:dashboards ZZC context", "context")
  end

  test "a quoted in: decodes a backslash escape and an unquoted one keeps it" do
    assert Readers.entity_for_query(~S(in:"dev\ices" limit:1)) == "devices"
    assert Readers.entity_for_query(~S(in:dev\ices limit:1)) == ~S(dev\ices)
    assert Readers.entity_for_query(~S(in:"logs" limit:1)) == "logs"
  end

  test "ordinary installations keep CNPG as the serving authority" do
    assert Readers.mode_for(:metrics) == nil
    assert Readers.backend(:metrics) == :cnpg
    assert Readers.backend(:logs) == :cnpg
    assert Readers.backend(:events) == :cnpg
  end

  # NetFlow has no CNPG serving path. Routing it to CNPG when the warehouse is
  # off produces a second, divergent answer to the same question, so the router
  # refuses instead.
  test "flows refuse to serve without the warehouse" do
    assert Readers.mode_for(:flows) == {:error, :starrocks_required}
    assert Readers.mode_for("flows") == {:error, :starrocks_required}
    assert Readers.mode_for("attributed_flows") == {:error, :starrocks_required}
    assert Readers.backend(:flows) == {:error, :starrocks_required}

    assert Readers.fetch(:flows, %{
             cnpg: fn -> flunk("flows must never read CNPG") end,
             starrocks: fn -> :starrocks_branch end
           }) == {:error, :starrocks_required}
  end

  test "flows are served from the warehouse when it is enabled" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, true))

    try do
      assert Readers.mode_for("flows") == "starrocks"
      assert Readers.mode_for("attributed_flows") == "starrocks"
      assert Readers.backend(:flows) == :starrocks

      assert Readers.fetch(:flows, %{
               cnpg: fn -> :cnpg_branch end,
               starrocks: fn -> :starrocks_branch end
             }) == :starrocks_branch

      # Inventory has no warehouse table; its rows stay in CNPG.
      assert Readers.mode_for("devices") == nil
      assert Readers.backend("devices") == :cnpg
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "legacy sysmon aliases follow the metrics serving backend" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      for {enabled, expected} <- [{true, :starrocks}, {false, :cnpg}] do
        Application.put_env(
          :serviceradar_core,
          StarRocks,
          Keyword.put(prev, :enabled, enabled)
        )

        for entity <-
              ~w(cpu cpu_metrics memory memory_metrics disk disk_metrics processes process_metrics) do
          assert Readers.fetch(entity, %{
                   cnpg: fn -> :cnpg end,
                   starrocks: fn -> :starrocks end
                 }) == expected
        end
      end
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "gNMI SRQL reads StarRocks with the warehouse enabled and CNPG without it" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    spellings = ["gnmi_metrics", "gnmi_metric", "gnmi", "GNMI_METRICS"]

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      for entity <- spellings do
        assert Readers.mode_for(entity) == "starrocks"
        assert Readers.backend(entity) == :starrocks
      end

      query =
        ~s(in:gnmi_metrics device_id:"sr:synth-leaf-01" interface:"Ethernet1/1" time:last_1h)

      assert query |> Readers.entity_for_query() |> Readers.mode_for() == "starrocks"

      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, false))

      for entity <- spellings do
        assert Readers.mode_for(entity) == nil
        assert Readers.backend(entity) == :cnpg
      end
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  # With the warehouse enabled the CNPG MTR tables stop receiving rows, so MTR
  # SRQL must read StarRocks then, and only CNPG when it is off -- never both.
  test "MTR SRQL reads StarRocks with the warehouse enabled and CNPG without it" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      for entity <- ["mtr_traces", "mtr_hops", "MTR_HOPS", "mtr_hop_stats"] do
        assert Readers.mode_for(entity) == "starrocks"
        assert Readers.backend(entity) == :starrocks
      end

      query = "in:mtr_hops time:last_24h stats:count() as n by addr"
      assert query |> Readers.entity_for_query() |> Readers.mode_for() == "starrocks"

      assert Readers.fetch(:mtr, %{
               cnpg: fn -> flunk("MTR must not read CNPG with the warehouse enabled") end,
               starrocks: fn -> :starrocks_branch end
             }) == :starrocks_branch

      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, false))

      for entity <- ["mtr_traces", "mtr_hops", "mtr_hop_stats"] do
        assert Readers.mode_for(entity) == nil
        assert Readers.backend(entity) == :cnpg
      end

      assert Readers.fetch(:mtr, %{
               cnpg: fn -> :cnpg_branch end,
               starrocks: fn -> flunk("MTR must not read StarRocks when disabled") end
             }) == :cnpg_branch
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  # BMP routing events are written to the warehouse only when it is enabled,
  # so they follow the MTR rule, with every entity spelling.
  test "BMP SRQL reads StarRocks with the warehouse enabled and CNPG without it" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    spellings = ["bmp_events", "bmp_event", "bmp_routing_events", "BMP_EVENTS"]

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      for entity <- spellings do
        assert Readers.mode_for(entity) == "starrocks"
        assert Readers.backend(entity) == :starrocks
      end

      query = "in:bmp_events router_ip:192.0.2.10 time:last_1h"
      assert query |> Readers.entity_for_query() |> Readers.mode_for() == "starrocks"

      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, false))

      for entity <- spellings do
        assert Readers.mode_for(entity) == nil
        assert Readers.backend(entity) == :cnpg
      end
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  # OTel metric samples and points, and spans with the summaries derived from
  # them, are written to the warehouse only when it is enabled, so they follow
  # the MTR rule, with every entity spelling.
  test "OTel metrics and traces SRQL read StarRocks with the warehouse enabled and CNPG without it" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    spellings = [
      "otel_metrics",
      "metrics",
      "OTEL_METRICS",
      "otel_metric_points",
      "metric_points",
      "otel_traces",
      "traces",
      "trace_spans",
      "otel_trace_summaries",
      "trace_summaries",
      "traces_summaries"
    ]

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      for entity <- spellings do
        assert Readers.mode_for(entity) == "starrocks"
        assert Readers.backend(entity) == :starrocks
      end

      query = ~s|in:otel_metric_points time:last_24h stats:"count() as points by metric_name"|
      assert query |> Readers.entity_for_query() |> Readers.mode_for() == "starrocks"

      assert Readers.backend(:otel_traces) == :starrocks

      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, false))

      for entity <- spellings do
        assert Readers.mode_for(entity) == nil
        assert Readers.backend(entity) == :cnpg
      end

      assert Readers.backend(:otel_traces) == :cnpg
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "enabled? is true only for a real boolean" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, false))
      refute Readers.enabled?()

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      assert Readers.enabled?()

      # Only a real boolean enables it; a stray string from hand-written config does not.
      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, "true"))
      refute Readers.enabled?()

      Application.put_env(:serviceradar_core, StarRocks, [])
      refute Readers.enabled?()
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "metrics read StarRocks whenever the warehouse is enabled" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      hourly = ~w(timeseries_metric_interface_hourly timeseries_metrics_interface_hourly
                  interface_timeseries_metrics_hourly interface_metrics_hourly
                  timeseries_metric_disk_hourly timeseries_metrics_disk_hourly)

      for entity <- hourly, do: assert(Readers.mode_for(entity) == "starrocks")

      assert Readers.mode_for("timeseries_metrics") == "starrocks"
      assert Readers.mode_for("snmp") == "starrocks"
      assert Readers.mode_for("rperf_metrics") == "starrocks"
      assert Readers.mode_for("netperf") == "starrocks"
      assert Readers.mode_for("netperf_metrics") == "starrocks"
      assert Readers.backend(:metrics) == :starrocks

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, false)
      )

      for entity <- hourly, do: assert(Readers.mode_for(entity) == nil)

      assert Readers.mode_for("timeseries_metrics") == nil
      assert Readers.mode_for("snmp") == nil
      assert Readers.mode_for("netperf") == nil
      assert Readers.mode_for("netperf_metrics") == nil
      assert Readers.backend(:metrics) == :cnpg
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "logs and events read StarRocks with the warehouse enabled and CNPG without it" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, true))

    try do
      assert Readers.mode_for("logs") == "starrocks"
      assert Readers.backend(:logs) == :starrocks
      assert Readers.backend(:events) == :starrocks
      assert Readers.mode_for("alerts") == nil
      assert Readers.backend(:alerts) == :cnpg

      # Backend routing happens on the raw entity string, so every spelling the
      # SRQL parser accepts for a warehouse-served event entity has to reach the
      # same backend. A missing alias serves one spelling from StarRocks and
      # another from CNPG, over different retention windows, with no error.
      event_aliases = ~w(
        events activity
        security_findings security_finding findings finding
        scan_activity scan_activities security_scans scanner_activity
        dns_activity dns_activities dns_security_activity powerdns pdns
      )

      for spelling <- event_aliases do
        assert Readers.mode_for(spelling) == "starrocks",
               "#{spelling} did not route to the warehouse"
      end

      Application.put_env(:serviceradar_core, StarRocks, Keyword.put(prev, :enabled, false))

      for spelling <- ["logs" | event_aliases] do
        assert Readers.mode_for(spelling) == nil
        assert Readers.backend(spelling) == :cnpg
      end
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "Horizon ISP accountability requires StarRocks and never falls back to CNPG" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, false)
      )

      assert Readers.dataset_for_entity("horizon_isp_accountability") ==
               :horizon_isp_accountability

      assert Readers.mode_for("horizon_isp_accountability") == {:error, :starrocks_required}
      assert Readers.backend(:horizon_isp_accountability) == {:error, :starrocks_required}

      assert Readers.fetch("horizon_isp_accountability", %{
               cnpg: fn -> flunk("horizon_isp_accountability must never read CNPG") end,
               starrocks: fn -> :starrocks_branch end
             }) == {:error, :starrocks_required}

      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :enabled, true)
      )

      assert Readers.mode_for("horizon_isp_accountability") == "starrocks"
      assert Readers.backend(:horizon_isp_accountability) == :starrocks

      assert "in:horizon_isp_accountability time:last_24h limit:10"
             |> Readers.entity_for_query()
             |> Readers.mode_for() == "starrocks"
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end
end
