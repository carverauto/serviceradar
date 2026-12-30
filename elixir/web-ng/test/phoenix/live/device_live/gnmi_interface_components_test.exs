defmodule ServiceRadarWebNGWeb.DeviceLive.GnmiInterfaceComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries.Metrics, as: TimeseriesMetrics
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries.SeriesData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceComponents
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsSection
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceTable
  alias ServiceRadarWebNGWeb.InterfaceLive.Show, as: InterfaceShow
  alias ServiceRadarWebNGWeb.InterfaceLive.Show.Data, as: InterfaceShowData

  @moduletag :db_free

  defmodule GnmiMixedSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query("in:interfaces" <> _, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "device_id" => "sr:synth-leaf-01",
             "interface_uid" => "ifindex:4",
             "if_index" => 4,
             "if_name" => "Ethernet1/1",
             "if_descr" => "Uplink Spine-01"
           }
         ]
       }}
    end

    def query("in:gnmi_metrics" <> _, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "interface" => "Ethernet1/1",
             "metric_name" => "gnmi.interface.in_octets",
             "timestamp" => "2026-01-01T00:05:00Z",
             "value" => 12_500
           },
           %{
             "interface" => "Ethernet1/2",
             "metric_name" => "gnmi.interface.mtu",
             "timestamp" => "2026-01-01T00:05:10Z",
             "value" => 9216
           }
         ]
       }}
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
  end

  test "merge_gnmi_interfaces preserves real if_index and appends gNMI-only interfaces" do
    inventory = [
      %{
        "interface_uid" => "ifindex:4",
        "if_index" => 4,
        "if_name" => "Ethernet1/1",
        "if_descr" => "Uplink Spine-01",
        "speed_bps" => 100_000_000_000
      }
    ]

    merged =
      InterfaceData.merge_gnmi_interfaces(inventory, GnmiMixedSRQL, "sr:synth-leaf-01", %{})

    assert length(merged) == 2

    eth1 = Enum.find(merged, &(&1["if_name"] == "Ethernet1/1"))
    assert eth1["if_index"] == 4
    assert eth1["gnmi_available"] == true
    assert "gnmi.interface.in_octets" in eth1["gnmi_metrics_available"]

    eth2 = Enum.find(merged, &(&1["if_name"] == "Ethernet1/2"))
    assert eth2["interface_uid"] == "gnmi:Ethernet1/2"
    assert is_nil(eth2["if_index"])
    assert eth2["gnmi_available"] == true
  end

  test "interface_table renders gNMI source badge and never fabricates a numeric ifIndex" do
    html =
      render_component(&InterfaceTable.table/1,
        interfaces: [
          %{
            "interface_uid" => "gnmi:Ethernet1/2",
            "if_index" => nil,
            "if_name" => "Ethernet1/2",
            "gnmi_available" => true,
            "gnmi_last_observed_at" => ~U[2026-01-01 00:05:10Z]
          }
        ],
        selected_interfaces: MapSet.new(),
        favorited_interfaces: MapSet.new(),
        device_uid: "sr:synth-leaf-01",
        timezone: "Etc/UTC",
        can_edit: true,
        interface_metrics_busy: false
      )

    doc = LazyHTML.from_fragment(html)
    assert doc |> LazyHTML.query("[data-testid='interface-source-gnmi']") |> Enum.any?()
    assert LazyHTML.text(doc) =~ "Ethernet1/2"
    assert LazyHTML.text(doc) =~ "gNMI"
  end

  test "gnmi_telemetry_card shows gNMI Candidate badge, respects probe permissions, and renders probe output" do
    gnmi_context = %{
      candidate: %{"detected" => true, "port" => 9339, "confidence" => "high", "protocol" => "gnmi"},
      assignment: %{
        id: "33333333-3333-4333-8333-333333333333",
        profile_id: "11111111-1111-4111-8111-111111111111",
        endpoint: "192.0.2.11:9339",
        pool_id: "pool-edge-01",
        sync_status: :synced,
        last_puback_at: ~U[2026-01-01 00:05:00Z],
        gap_count: 0,
        redacted_error: nil
      },
      assignments: []
    }

    probe_result = %{
      supported: true,
      has_proto: true,
      openconfig_interfaces_supported: true,
      gnmi_version: "0.10.0",
      latency_ms: 14,
      supported_encodings: ["PROTO", "JSON_IETF"],
      supported_models: [%{"name" => "openconfig-interfaces", "version" => "2.4.1"}]
    }

    permitted_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-leaf-01",
        gnmi_context: gnmi_context,
        can_probe_gnmi: true,
        gnmi_probe_loading: false,
        gnmi_probe_result: probe_result,
        gnmi_probe_error: nil,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(permitted_html)
    assert doc |> LazyHTML.query("#gnmi-candidate-badge") |> Enum.any?()
    assert doc |> LazyHTML.query("#test-gnmi-capabilities-button") |> Enum.any?()

    result_text = doc |> LazyHTML.query("#gnmi-capabilities-result") |> LazyHTML.text()
    assert result_text =~ "PROTO"
    assert result_text =~ "openconfig-interfaces"

    readonly_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-leaf-01",
        gnmi_context: %{gnmi_context | assignment: nil},
        can_probe_gnmi: false,
        gnmi_probe_loading: false,
        gnmi_probe_result: nil,
        gnmi_probe_error: nil,
        timezone: "Etc/UTC"
      )

    readonly_doc = LazyHTML.from_fragment(readonly_html)
    assert readonly_doc |> LazyHTML.query("#gnmi-onboard-candidate-button") |> Enum.any?()
    assert Enum.empty?(LazyHTML.query(readonly_doc, "#test-gnmi-capabilities-button"))
  end

  test "gnmi_telemetry_card omits panel on non-gNMI host even when can_probe_gnmi is true" do
    html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-host-01",
        gnmi_context: nil,
        can_probe_gnmi: true,
        gnmi_probe_loading: false,
        gnmi_probe_result: nil,
        gnmi_probe_error: nil,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(html)
    assert Enum.empty?(LazyHTML.query(doc, "#device-gnmi-panel"))
  end

  test "InterfaceLive.Show.Data.load_interface loads matching interface on multi-interface gNMI device" do
    {loaded, error} =
      InterfaceShowData.load_interface(GnmiMixedSRQL, "sr:synth-leaf-01", "ifindex:4", %{})

    assert is_nil(error)
    assert loaded["interface_uid"] == "ifindex:4"
    assert loaded["if_name"] == "Ethernet1/1"
    assert loaded["gnmi_available"] == true
    assert "gnmi.interface.in_octets" in loaded["gnmi_metrics_available"]
  end

  defmodule StarRocksJsonTagsGnmiSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query("in:gnmi_metrics" <> _ = query, _opts) do
      cond do
        String.contains?(query, "agg:rate") and String.contains?(query, "in_errors") ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.in_discards",
                 "value" => 0.2
               }
             ]
           }}

        String.contains?(query, "agg:rate") and String.contains?(query, "in_octets") ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.in_octets",
                 "value" => 500_000_000.0
               },
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.out_octets",
                 "value" => 250_000_000.0
               }
             ]
           }}

        String.contains?(query, "agg:avg") and String.contains?(query, "gnmi.interface.mtu") ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.mtu",
                 "value" => 9216.0
               }
             ]
           }}

        String.contains?(query, "agg:rate") or String.contains?(query, "agg:avg") ->
          {:ok, %{"results" => []}}

        true ->
          {:ok,
           %{
             "results" => [
               %{
                 "metric_name" => "gnmi.interface.in_octets",
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "tags" => ~s({"source":"gnmi","interface":"ethernet-1/1"}),
                 "value" => 10_000
               },
               %{
                 "metric_name" => "gnmi.interface.in_discards",
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "tags" => ~s({"source":"gnmi","interface":"ethernet-1/1"}),
                 "value" => 4
               },
               %{
                 "metric_name" => "gnmi.interface.mtu",
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "tags" => ~s({"source":"gnmi","interface":"ethernet-1/1"}),
                 "value" => 9216
               }
             ]
           }}
      end
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
  end

  test "StarRocks JSON-string tags merge into gNMI interfaces, auto-preview charts, and compute accurate utilization" do
    inventory = [
      %{
        "interface_uid" => "ifindex:32768",
        "if_index" => 32_768,
        "if_name" => "ethernet-1/1",
        "speed_bps" => 1_000_000_000
      }
    ]

    merged =
      InterfaceData.merge_gnmi_interfaces(inventory, StarRocksJsonTagsGnmiSRQL, "sr:synth-srl-01", %{})

    assert [iface] = merged
    assert iface["gnmi_available"] == true
    assert iface["telemetry_source"] == "gnmi"
    assert "gnmi.interface.mtu" in iface["gnmi_metrics_available"]

    # With 0 favorited interfaces, active gNMI interfaces auto-preview live charts and MTU/utilization gauges.
    metrics =
      InterfaceData.load_interface_metrics(
        StarRocksJsonTagsGnmiSRQL,
        "sr:synth-srl-01",
        MapSet.new(),
        MapSet.new(),
        merged,
        %{}
      )

    assert metrics.gnmi_auto_preview == true
    assert metrics.gnmi_interface_count == 1
    assert length(metrics.panels) == 1
    assert length(metrics.gnmi_extra_panels) == 1
    # 500_000_000 bps on a 1 Gbps link is 50.0% (must not double-multiply by 8).
    assert [%{interface: "ethernet-1/1", mtu: 9216, utilization_pct: 50.0}] = metrics.gnmi_gauges

    # Timeseries plugin formats gNMI octets as bits/sec and humanizes legends.
    assert TimeseriesMetrics.traffic_series?("gnmi.interface.in_octets")
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.in_octets", %{}, :rate) == :bits_per_sec
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.in_errors", %{}, :rate) == :errors_per_sec
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.in_discards", %{}, :rate) == :count_per_sec
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.mtu", %{}, :none) == :bytes
    assert TimeseriesMetrics.humanize_series_name("gnmi.interface.in_octets") == "Inbound Traffic"
    assert TimeseriesMetrics.humanize_series_name("gnmi.interface.fcs_errors") == "FCS Errors"

    # Enabling metrics for a gNMI interface succeeds instead of raising CaseClauseError.
    assert {:ok, %{metrics_enabled: true, metrics_selected: ["gnmi.interface.in_octets", "gnmi.interface.out_octets"]}} =
             InterfaceData.enabled_attrs({:ok, nil}, :gnmi)

    # Metrics section renders auto-preview heading and MTU/utilization gauge without showing empty favorite state.
    section_html =
      render_component(&InterfaceMetricsSection.interface_metrics_section/1,
        metrics: %{metrics | panels: [], gnmi_extra_panels: []},
        device_uid: "sr:synth-srl-01",
        timezone: "Etc/UTC",
        can_edit: true
      )

    section_doc = LazyHTML.from_fragment(section_html)
    section_text = LazyHTML.text(section_doc)
    assert section_text =~ "Live gNMI Streaming Metrics"
    assert section_text =~ "MTU 9216 B"
    assert section_text =~ "Utilization 50.0%"
    assert section_doc |> LazyHTML.query("#gnmi-live-stream-indicator") |> LazyHTML.text() =~ "Live"
    assert section_doc |> LazyHTML.query("#interface-metrics-window-selector") |> Enum.any?()
    refute section_text =~ "No favorited interfaces yet"
  end

  test "Timeseries utilization normalizes bits/sec gNMI rates against bytes/sec link capacity" do
    t0 = ~U[2026-01-01 00:00:00Z]
    t1 = ~U[2026-01-01 00:01:00Z]
    max_speed_bytes_per_sec = 125_000_000.0

    gnmi_series =
      SeriesData.build_series_data(
        [
          {"gnmi.interface.in_octets", [{t0, 500_000_000.0}, {t1, 500_000_000.0}]},
          {"gnmi.interface.out_octets", [{t0, 250_000_000.0}, {t1, 250_000_000.0}]}
        ],
        rate_mode: :rate,
        max_speed: max_speed_bytes_per_sec
      )

    assert Enum.map(gnmi_series, & &1.utilization) == [50.0, 25.0]

    {[combined], []} =
      SeriesData.resolve_chart_groups(
        gnmi_series,
        false,
        :combined,
        max_speed_bytes_per_sec,
        false,
        "Interface Traffic"
      )

    assert Enum.map(combined.series, & &1.utilization) == [50.0, 25.0]

    snmp_series =
      SeriesData.build_series_data(
        [{"ifHCInOctets", [{t0, 62_500_000.0}, {t1, 62_500_000.0}]}],
        rate_mode: :rate,
        max_speed: max_speed_bytes_per_sec
      )

    assert [%{utilization: 50.0}] = snmp_series
  end

  defmodule RecordingSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(query, _opts) do
      send(owner_pid(), {:srql, query})
      {:ok, %{"results" => []}}
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})

    defp owner_pid do
      case Process.get(:"$callers") do
        [_ | _] = callers -> List.last(callers)
        _ -> self()
      end
    end
  end

  defmodule ParallelGnmiSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query("in:interfaces" <> _, %{scope: %{barrier: barrier}}) do
      await_barrier(barrier, :interfaces)

      {:ok,
       %{
         "results" => [
           %{
             "device_id" => "sr:synth-leaf-01",
             "interface_uid" => "ifindex:4",
             "if_index" => 4,
             "if_name" => "Ethernet1/1",
             "if_descr" => "Uplink Spine-01"
           }
         ]
       }}
    end

    def query("in:gnmi_metrics" <> _ = query, %{scope: scope}) do
      panel = classify_gnmi_query(query)
      iface = extract_interface(query)

      if barrier = Map.get(scope, :barrier) do
        key = if panel == :summary, do: :gnmi_summary, else: {iface, panel}
        await_barrier(barrier, key)
      end

      if MapSet.member?(Map.get(scope, :exit_on, MapSet.new()), {iface, panel}) do
        exit(:"#{panel}_boom")
      end

      gnmi_response(iface, panel)
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{scope: %{}})

    defp await_barrier(barrier, key) do
      send(barrier, {:enter, key, self()})

      receive do
        :barrier_release -> :ok
        :barrier_timeout -> exit(:barrier_timeout)
      after
        2_500 -> exit(:barrier_timeout)
      end
    end

    defp classify_gnmi_query(query) do
      cond do
        String.contains?(query, "gnmi.interface.in_octets") -> :counter
        String.contains?(query, "gnmi.interface.fcs_errors") -> :errors
        String.contains?(query, "gnmi.qos.queue_drops") -> :qos
        String.contains?(query, "gnmi.transceiver.tx_power") -> :optics
        String.contains?(query, "gnmi.interface.mtu") -> :mtu
        true -> :summary
      end
    end

    defp extract_interface(query) do
      case Regex.run(~r/interface:"([^"]+)"/, query) do
        [_, iface] -> iface
        _ -> nil
      end
    end

    defp gnmi_response(_iface, :summary) do
      {:ok,
       %{
         "results" => [
           %{
             "interface" => "Ethernet1/2",
             "metric_name" => "gnmi.interface.mtu",
             "timestamp" => "2026-01-01T00:05:10Z",
             "value" => 9216
           }
         ]
       }}
    end

    defp gnmi_response(iface, :counter) do
      bps = if iface == "ethernet-1/1", do: 500_000_000.0, else: 250_000_000.0

      {:ok,
       %{
         "results" => [
           %{
             "timestamp" => "2026-01-01T00:05:00Z",
             "series" => "gnmi.interface.in_octets",
             "value" => bps
           }
         ]
       }}
    end

    defp gnmi_response(_iface, :errors) do
      {:ok,
       %{
         "results" => [
           %{
             "timestamp" => "2026-01-01T00:05:00Z",
             "series" => "gnmi.interface.in_discards",
             "value" => 1.0
           }
         ]
       }}
    end

    defp gnmi_response(_iface, :qos) do
      {:ok,
       %{
         "results" => [
           %{
             "timestamp" => "2026-01-01T00:05:00Z",
             "series" => "gnmi.qos.queue_drops",
             "value" => 2.0
           }
         ]
       }}
    end

    defp gnmi_response(_iface, :optics) do
      {:ok,
       %{
         "results" => [
           %{
             "timestamp" => "2026-01-01T00:05:00Z",
             "series" => "gnmi.transceiver.tx_power",
             "value" => -1.5
           }
         ]
       }}
    end

    defp gnmi_response(iface, :mtu) do
      mtu = if iface == "ethernet-1/1", do: 9216.0, else: 9000.0

      {:ok,
       %{
         "results" => [
           %{
             "timestamp" => "2026-01-01T00:05:00Z",
             "series" => "gnmi.interface.mtu",
             "value" => mtu
           }
         ]
       }}
    end
  end

  defmodule ScopedGnmiInterfaceSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query("in:interfaces" <> _ = query, _opts) do
      send_to_caller({:srql, query})

      {:ok,
       %{
         "results" => [
           %{
             "device_id" => "sr:synth-leaf-01",
             "interface_uid" => "ifindex:4",
             "if_index" => 4,
             "if_name" => "Ethernet1/1",
             "if_descr" => "Uplink Spine-01"
           }
         ]
       }}
    end

    def query("in:gnmi_metrics" <> _ = query, _opts) do
      send_to_caller({:srql, query})

      {:ok,
       %{
         "results" => [
           %{
             "interface" => "Ethernet1/1",
             "metric_name" => "gnmi.interface.in_octets",
             "timestamp" => "2026-01-01T00:05:00Z",
             "value" => 12_500
           }
         ]
       }}
    end

    def query(query, _opts) do
      send_to_caller({:srql, query})
      {:ok, %{"results" => []}}
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})

    defp send_to_caller(msg) do
      target =
        case Process.get(:"$callers") do
          [caller | _] when is_pid(caller) -> caller
          _ -> self()
        end

      send(target, msg)
    end
  end

  defmodule ParallelShowGnmiSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(query, _opts) do
      caller =
        case Process.get(:"$callers") do
          callers when is_list(callers) and callers != [] -> List.last(callers)
          _ -> self()
        end

      cond do
        query =~ "gnmi.interface.in_octets" ->
          send(caller, {:panel_started, :counter, self()})
          wait_for_release!()
          {:ok, %{"results" => [sample("gnmi.interface.in_octets", 100.0)]}}

        query =~ "gnmi.interface.fcs_errors" ->
          send(caller, {:panel_started, :errors, self()})
          wait_for_release!()
          {:ok, %{"results" => [sample("gnmi.interface.fcs_errors", 1.0)]}}

        query =~ "gnmi.qos.queue_drops" ->
          exit(:simulated_panel_timeout)

        query =~ "gnmi.transceiver.tx_power" ->
          {:ok, %{"results" => [sample("gnmi.transceiver.tx_power", -2.5)]}}

        query =~ "gnmi.interface.mtu" ->
          {:ok, %{"results" => [sample("gnmi.interface.mtu", 9216.0)]}}

        true ->
          {:ok, %{"results" => []}}
      end
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})

    defp wait_for_release! do
      receive do
        :release -> :ok
      after
        2_000 -> raise "gNMI panel queries did not run concurrently"
      end
    end

    defp sample(series, value) do
      %{"series" => series, "timestamp" => "2026-01-01T00:05:00Z", "value" => value}
    end
  end

  test "gNMI family queries run even when displaced from summary and deduplicate individual selected error counters" do
    iface = %{
      "interface_uid" => "ifindex:32768",
      "if_index" => 32_768,
      "if_name" => "ethernet-1/1",
      "gnmi_available" => true,
      "telemetry_source" => "gnmi",
      "gnmi_metrics_available" => ["gnmi.interface.in_octets"],
      "metrics_selected" => ["gnmi.interface.in_octets", "gnmi.interface.in_errors"]
    }

    InterfaceData.load_interface_metrics(
      RecordingSRQL,
      "sr:synth-srl-01",
      MapSet.new(["ifindex:32768"]),
      MapSet.new(["ifindex:32768"]),
      [iface],
      %{}
    )

    queries = collect_queries()
    assert Enum.any?(queries, &(&1 =~ "gnmi.interface.mtu"))
    assert Enum.any?(queries, &(&1 =~ "gnmi.qos.queue_drops"))
    assert Enum.any?(queries, &(&1 =~ "gnmi.transceiver.tx_power"))

    error_query = Enum.find(queries, &(&1 =~ "gnmi.interface.fcs_errors"))
    assert is_binary(error_query)
    assert error_query =~ "gnmi.interface.in_discards"
    assert error_query =~ "gnmi.interface.out_errors"
    refute error_query =~ "gnmi.interface.in_errors"

    settings = %InterfaceSettings{
      metrics_enabled: true,
      metrics_selected: ["gnmi.interface.in_octets", "gnmi.interface.in_errors"]
    }

    empty =
      InterfaceShowData.load_interface_metrics(
        RecordingSRQL,
        "sr:synth-srl-01",
        iface,
        settings,
        %{},
        time_range: "last_15m"
      )

    detail_queries = collect_queries()
    assert Enum.any?(detail_queries, &(&1 =~ "gnmi.interface.mtu"))
    detail_error_query = Enum.find(detail_queries, &(&1 =~ "gnmi.interface.fcs_errors"))
    assert is_binary(detail_error_query)
    refute detail_error_query =~ "gnmi.interface.in_errors"
    assert empty.message == "No gNMI samples matched interface ethernet-1/1 in the last 15 minutes."
  end

  test "hidden gNMI interfaces suppress queries and show gNMI hidden state across Device and Interface Details" do
    raw_gnmi = %{
      "interface_uid" => "ifindex:32768",
      "if_index" => 32_768,
      "if_name" => "ethernet-1/1",
      "gnmi_available" => true
    }

    [default_row] = InterfaceData.apply_interface_settings([raw_gnmi], %{})
    assert default_row["metrics_enabled"] == true

    hidden_setting = %InterfaceSettings{
      interface_uid: "ifindex:32768",
      favorited: true,
      metrics_enabled: false,
      metrics_selected: []
    }

    [hidden_row] = InterfaceData.apply_interface_settings([raw_gnmi], %{"ifindex:32768" => hidden_setting})
    assert hidden_row["metrics_enabled"] == false
    refute InterfaceData.gnmi_charts_active?([hidden_row], MapSet.new())
    refute InterfaceData.gnmi_charts_active?([hidden_row], MapSet.new(["ifindex:32768"]))

    auto_preview =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:synth-srl-01",
        MapSet.new(),
        MapSet.new(),
        [hidden_row],
        %{}
      )

    refute_received {:srql, _}
    refute auto_preview.has_gnmi

    favorited_hidden =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:synth-srl-01",
        MapSet.new(["ifindex:32768"]),
        MapSet.new(),
        [hidden_row],
        %{}
      )

    refute_received {:srql, _}
    refute favorited_hidden.has_gnmi
    assert favorited_hidden.message =~ "gNMI charts are hidden"

    detail_hidden =
      InterfaceShowData.load_interface_metrics(
        RecordingSRQL,
        "sr:synth-srl-01",
        raw_gnmi,
        hidden_setting,
        %{},
        time_range: "last_1h"
      )

    refute_received {:srql, _}
    assert detail_hidden.panels == []
    assert detail_hidden.message =~ "gNMI charts are hidden"
    refute detail_hidden.message =~ "SNMP"
  end

  test "device chart window and gNMI active state align with displayed favorites" do
    gnmi_iface = %{
      "interface_uid" => "ifindex:1",
      "if_index" => 1,
      "if_name" => "ethernet-1/1",
      "gnmi_available" => true
    }

    snmp_iface = %{
      "interface_uid" => "ifindex:2",
      "if_index" => 2,
      "if_name" => "ethernet-1/2",
      "metrics_selected" => ["ifHCInOctets"],
      "available_metrics" => [%{"name" => "ifHCInOctets", "oid" => "1.3.6.1.2.1.31.1.1.1.6"}]
    }

    interfaces = [gnmi_iface, snmp_iface]
    snmp_only_favs = MapSet.new(["ifindex:2"])
    mixed_favs = MapSet.new(["ifindex:1", "ifindex:2"])

    refute InterfaceData.gnmi_charts_active?(interfaces, snmp_only_favs)
    assert InterfaceData.gnmi_charts_active?(interfaces, mixed_favs)

    snmp_only_metrics =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:synth-srl-01",
        snmp_only_favs,
        snmp_only_favs,
        interfaces,
        %{}
      )

    refute snmp_only_metrics.has_gnmi
    assert [snmp_query] = collect_queries()
    assert snmp_query =~ "in:snmp_metrics"
    assert snmp_query =~ "time:last_24h"

    mixed_metrics =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:synth-srl-01",
        mixed_favs,
        mixed_favs,
        interfaces,
        %{}
      )

    assert mixed_metrics.has_gnmi
    assert mixed_metrics.time_range == "last_1h"
    mixed_queries = collect_queries()
    assert Enum.any?(mixed_queries, &(&1 =~ "in:snmp_metrics" and &1 =~ "time:last_1h"))
    assert Enum.any?(mixed_queries, &(&1 =~ "in:gnmi_metrics" and &1 =~ "time:last_1h"))
  end

  test "disconnected InterfaceLive.Show window change updates range without running synchronous SRQL" do
    socket = %Phoenix.LiveView.Socket{
      transport_pid: nil,
      assigns: %{
        __changed__: %{},
        device_uid: "sr:synth-srl-01",
        interface_uid: "ifindex:1",
        interface: %{"if_name" => "ethernet-1/1", "gnmi_available" => true},
        settings: nil,
        current_scope: %{},
        metrics_time_range: "last_1h",
        gnmi_refresh_timer: nil,
        metrics_request_ref: nil,
        metrics: %{panels: [:existing], error: nil, message: nil}
      }
    }

    assert {:noreply, updated} =
             InterfaceShow.handle_event("set_interface_metrics_time_range", %{"range" => "last_6h"}, socket)

    assert updated.assigns.metrics_time_range == "last_6h"
    assert updated.assigns.metrics == %{panels: [:existing], error: nil, message: nil}
    assert is_nil(updated.assigns.metrics_request_ref)
  end

  test "load_interface scopes gNMI summary queries to one interface and honors enrich_gnmi: false" do
    {loaded_gnmi, nil} =
      InterfaceShowData.load_interface(ScopedGnmiInterfaceSRQL, "sr:synth-leaf-01", "gnmi:Ethernet1/1", %{})

    assert loaded_gnmi["gnmi_available"] == true
    [gnmi_query] = collect_queries()
    assert gnmi_query =~ ~s(in:gnmi_metrics device_id:"sr:synth-leaf-01" interface:"Ethernet1/1")
    assert gnmi_query =~ "limit:50"

    {loaded_snmp, nil} =
      InterfaceShowData.load_interface(ScopedGnmiInterfaceSRQL, "sr:synth-leaf-01", "ifindex:4", %{})

    assert loaded_snmp["gnmi_available"] == true
    snmp_queries = collect_queries()
    assert Enum.any?(snmp_queries, &(&1 =~ "in:interfaces"))

    summary_query = Enum.find(snmp_queries, &(&1 =~ "in:gnmi_metrics"))
    assert summary_query =~ ~s(interface:"Ethernet1/1")
    assert summary_query =~ "limit:50"

    {unenriched, nil} =
      InterfaceShowData.load_interface(ScopedGnmiInterfaceSRQL, "sr:synth-leaf-01", "ifindex:4", %{}, enrich_gnmi: false)

    refute Map.get(unenriched, "gnmi_available", false)
    unenriched_queries = collect_queries()
    refute Enum.any?(unenriched_queries, &(&1 =~ "in:gnmi_metrics"))
  end

  @tag :capture_log
  test "fetch_gnmi_interface_metrics runs panel queries concurrently, preserves order, and tolerates panel exit" do
    iface = %{
      "interface_uid" => "ifindex:4",
      "if_index" => 4,
      "if_name" => "Ethernet1/1",
      "gnmi_available" => true,
      "telemetry_source" => "gnmi"
    }

    settings = %InterfaceSettings{
      metrics_enabled: true,
      metrics_selected: ["gnmi.interface.in_octets", "gnmi.interface.out_octets"]
    }

    task =
      Task.async(fn ->
        InterfaceShowData.load_interface_metrics(
          ParallelShowGnmiSRQL,
          "sr:synth-leaf-01",
          iface,
          settings,
          %{},
          time_range: "last_1h"
        )
      end)

    assert_receive {:panel_started, :counter, counter_pid}, 2_000
    assert_receive {:panel_started, :errors, errors_pid}, 2_000
    send(counter_pid, :release)
    send(errors_pid, :release)

    result = Task.await(task, 5_000)
    assert is_nil(result.error)

    prefixes = Enum.map(result.panels, fn panel -> panel.id |> String.split("-") |> Enum.take(2) |> Enum.join("-") end)
    assert prefixes == ["gnmi-counters", "gnmi-errors", "gnmi-optics", "gnmi-mtu"]
  end

  test "load_interface_metric_section ignores indexless gNMI references" do
    gnmi_only = %{
      "interface_uid" => "gnmi:Ethernet1/2",
      "if_index" => nil,
      "if_name" => "Ethernet1/2",
      "gnmi_available" => true
    }

    assert is_nil(
             InterfaceData.load_interface_metric_section(
               RecordingSRQL,
               "sr:synth-srl-01",
               %{"interface_uid" => "gnmi:Ethernet1/2"},
               [gnmi_only],
               %{}
             )
           )

    refute_received {:srql, _}
  end

  test "gnmi_telemetry_card preserves pending assignment status without historical streaming badge" do
    html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-srl-01",
        gnmi_context: %{
          candidate: nil,
          assignment: %{
            id: "33333333-3333-4333-8333-333333333333",
            endpoint: "192.0.2.11:9339",
            pool_id: "pool-edge-01",
            sync_status: :pending,
            last_puback_at: nil,
            gap_count: 0,
            redacted_error: nil
          },
          capabilities: nil,
          assignments: []
        },
        can_probe_gnmi: false,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(html)
    assert Enum.empty?(LazyHTML.query(doc, "#gnmi-streaming-live-badge"))
    assert doc |> LazyHTML.query("#gnmi-assignment-status-badge") |> LazyHTML.text() =~ "pending"
  end

  test "gnmi_telemetry_card supports standalone enable CTA and renders override editor with quick-picks" do
    empty_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-core-01",
        gnmi_context: nil,
        can_manage_gnmi: true,
        can_probe_gnmi: false,
        timezone: "Etc/UTC"
      )

    empty_doc = LazyHTML.from_fragment(empty_html)
    assert empty_doc |> LazyHTML.query("#gnmi-enable-device-button") |> Enum.any?()

    editor_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-core-01",
        gnmi_context: %{
          candidate: nil,
          assignment: nil,
          assignments: [],
          capabilities: %{"supported_models" => ["openconfig-qos"]},
          matched_profile: %{
            id: "11111111-1111-4111-8111-111111111111",
            name: "Core Fabric",
            pool_id: "pool-core-01",
            port: 6030,
            connection_mode: :dial_in,
            tls_mode: :verified_tls,
            preset: :standard_interface,
            sample_interval_seconds: 10,
            heartbeat_interval_seconds: 60
          },
          override: %{
            id: "22222222-2222-4222-8222-222222222222",
            enabled: false,
            pool_id: nil,
            port: nil,
            connection_mode: nil,
            tls_mode: nil,
            preset: nil,
            sample_interval_seconds: 5,
            heartbeat_interval_seconds: 30,
            interface_scope_mode: :selected,
            credential_secret_id: nil,
            credential_rule_id: nil,
            extra_subscriptions: [],
            extra_metric_mappings: []
          },
          interface_scope_mode: :selected,
          capability_suggestions: [
            %{
              id: "qos",
              label: "RoCEv2 / Lossless QoS",
              description: "QoS counters",
              matched_models: ["openconfig-qos"],
              subscriptions: [],
              metric_mappings: []
            }
          ]
        },
        can_manage_gnmi: true,
        can_probe_gnmi: true,
        gnmi_editor_open: true,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(editor_html)
    assert doc |> LazyHTML.query("#gnmi-inherited-profile-badge") |> LazyHTML.text() =~ "From profile: Core Fabric"
    assert doc |> LazyHTML.query("#gnmi-override-source-badge") |> LazyHTML.text() =~ "Override"
    assert doc |> LazyHTML.query("#gnmi-paused-badge") |> LazyHTML.text() =~ "Paused"
    assert doc |> LazyHTML.query("#gnmi-scope-mode-badge") |> LazyHTML.text() =~ "Selected"
    assert doc |> LazyHTML.query("#gnmi-revert-override-button") |> Enum.any?()
    assert doc |> LazyHTML.query("#gnmi-override-form") |> Enum.any?()
    assert doc |> LazyHTML.query("#gnmi-suggestion-qos") |> Enum.any?()
    assert Enum.empty?(LazyHTML.query(doc, "input[type='password']"))
  end

  test "interfaces_tab_content displays gNMI scope badge and InterfaceLive.Show.Components renders 9 counters" do
    tab_html =
      render_component(&InterfaceComponents.interfaces_tab_content/1,
        interfaces: [
          %{
            "interface_uid" => "gnmi:Ethernet1/1",
            "if_name" => "Ethernet1/1",
            "gnmi_available" => true,
            "metrics_enabled" => true
          }
        ],
        selected_interfaces: MapSet.new(),
        favorited_interfaces: MapSet.new(),
        device_uid: "sr:synth-core-01",
        timezone: "Etc/UTC",
        gnmi_context: %{interface_scope_mode: :selected}
      )

    tab_doc = LazyHTML.from_fragment(tab_html)
    assert tab_doc |> LazyHTML.query("#gnmi-interface-scope-badge") |> LazyHTML.text() =~ "Selected"

    counters_html =
      render_component(&ServiceRadarWebNGWeb.InterfaceLive.Show.Components.gnmi_counters/1,
        enabled: true,
        selected_counters: ["in_octets", "out_octets", "mtu"],
        scope_mode: :selected,
        can_edit: true,
        revoked: false
      )

    counters_doc = LazyHTML.from_fragment(counters_html)
    assert counters_doc |> LazyHTML.query("#gnmi-interface-toggle-enabled") |> Enum.any?()
    assert counters_doc |> LazyHTML.query("#gnmi-detail-scope-badge") |> LazyHTML.text() =~ "Selected"

    for counter <- ~w(in_octets out_octets in_errors out_errors in_discards out_discards fcs_errors mtu oper_status) do
      assert counters_doc |> LazyHTML.query("#gnmi-counter-toggle-#{counter}") |> Enum.any?()
    end
  end

  test "load_interfaces runs inventory and gNMI summary queries concurrently" do
    barrier = start_barrier(2, self())

    {interfaces, error} =
      InterfaceData.load_interfaces(ParallelGnmiSRQL, "sr:synth-leaf-01", %{barrier: barrier})

    assert is_nil(error)
    assert_received {:barrier_released, [:gnmi_summary, :interfaces]}
    assert Enum.map(interfaces, & &1["if_name"]) == ["Ethernet1/1", "Ethernet1/2"]
  end

  test "load_interface_metrics runs gNMI interfaces and panel queries concurrently in deterministic order" do
    interfaces = [
      %{
        "interface_uid" => "ifindex:1",
        "if_index" => 1,
        "if_name" => "ethernet-1/1",
        "speed_bps" => 1_000_000_000,
        "gnmi_available" => true,
        "telemetry_source" => "gnmi"
      },
      %{
        "interface_uid" => "ifindex:2",
        "if_index" => 2,
        "if_name" => "ethernet-1/2",
        "speed_bps" => 1_000_000_000,
        "gnmi_available" => true,
        "telemetry_source" => "gnmi"
      }
    ]

    barrier = start_barrier(10, self())

    metrics =
      InterfaceData.load_interface_metrics(
        ParallelGnmiSRQL,
        "sr:synth-leaf-01",
        MapSet.new(),
        MapSet.new(),
        interfaces,
        %{barrier: barrier}
      )

    assert_received {:barrier_released, keys}
    assert length(keys) == 10
    assert is_nil(metrics.error)

    assert Enum.map(metrics.panels, & &1.assigns.interface_label) == [
             "ethernet-1/1 (gNMI)",
             "ethernet-1/2 (gNMI)"
           ]

    assert Enum.map(metrics.gnmi_extra_panels, & &1.id) == [
             "gnmi-errors-ethernet-1/1",
             "gnmi-qos-ethernet-1/1",
             "gnmi-optics-ethernet-1/1",
             "gnmi-errors-ethernet-1/2",
             "gnmi-qos-ethernet-1/2",
             "gnmi-optics-ethernet-1/2"
           ]

    assert metrics.gnmi_gauges == [
             %{
               interface: "ethernet-1/1",
               mtu: 9216,
               utilization_pct: 50.0,
               speed_bps: 1_000_000_000
             },
             %{
               interface: "ethernet-1/2",
               mtu: 9000,
               utilization_pct: 25.0,
               speed_bps: 1_000_000_000
             }
           ]
  end

  @tag :capture_log
  test "load_interface_metrics isolates exiting gNMI optional and counter panels without crashing siblings" do
    interfaces = [
      %{
        "interface_uid" => "ifindex:1",
        "if_index" => 1,
        "if_name" => "ethernet-1/1",
        "speed_bps" => 1_000_000_000,
        "gnmi_available" => true,
        "telemetry_source" => "gnmi"
      },
      %{
        "interface_uid" => "ifindex:2",
        "if_index" => 2,
        "if_name" => "ethernet-1/2",
        "speed_bps" => 1_000_000_000,
        "gnmi_available" => true,
        "telemetry_source" => "gnmi"
      }
    ]

    exit_on = MapSet.new([{"ethernet-1/1", :qos}, {"ethernet-1/2", :counter}])

    metrics =
      InterfaceData.load_interface_metrics(
        ParallelGnmiSRQL,
        "sr:synth-leaf-01",
        MapSet.new(),
        MapSet.new(),
        interfaces,
        %{exit_on: exit_on}
      )

    assert is_nil(metrics.error)
    assert Enum.map(metrics.panels, & &1.assigns.interface_label) == ["ethernet-1/1 (gNMI)"]

    assert Enum.map(metrics.gnmi_extra_panels, & &1.id) == [
             "gnmi-errors-ethernet-1/1",
             "gnmi-optics-ethernet-1/1"
           ]

    assert metrics.gnmi_gauges == [
             %{
               interface: "ethernet-1/1",
               mtu: 9216,
               utilization_pct: 50.0,
               speed_bps: 1_000_000_000
             }
           ]
  end

  defp start_barrier(expected_count, notify_pid) do
    spawn_link(fn -> barrier_loop(expected_count, notify_pid, []) end)
  end

  defp barrier_loop(expected_count, notify_pid, waiting) do
    receive do
      {:enter, key, from} ->
        waiting = [{key, from} | waiting]

        if length(waiting) == expected_count do
          keys = waiting |> Enum.map(&elem(&1, 0)) |> Enum.sort()
          Enum.each(waiting, fn {_key, pid} -> send(pid, :barrier_release) end)
          send(notify_pid, {:barrier_released, keys})
        else
          barrier_loop(expected_count, notify_pid, waiting)
        end
    after
      2_000 ->
        Enum.each(waiting, fn {_key, pid} -> send(pid, :barrier_timeout) end)
        send(notify_pid, {:barrier_timeout, Enum.map(waiting, &elem(&1, 0))})
    end
  end

  defp collect_queries(acc \\ []) do
    receive do
      {:srql, query} -> collect_queries([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
