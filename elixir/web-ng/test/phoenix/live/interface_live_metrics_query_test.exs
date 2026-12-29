defmodule ServiceRadarWebNGWeb.InterfaceLive.MetricsQueryTest do
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm
  alias ServiceRadarWebNGWeb.InterfaceLive.Show

  @moduletag :unit
  @moduletag :db_free

  test "agent charts select only the requested host counters at the exact interface" do
    query =
      MetricsQuery.build_counter_query(
        "node-a",
        38,
        ["ifHCInOctets", "ifInOctets", "network.packets_sent", "ifInErrors"],
        :sysmon,
        time_range: "last_1h"
      )

    assert query =~ ~s(in:timeseries_metrics metric_type:sysmon.network device_id:"node-a" if_index:38 )
    assert query =~ ~s(metric_name:["network.bytes_recv","network.packets_sent"])
    assert query =~ "time:last_1h bucket:15s agg:rate series:metric_name"
    refute query =~ "ifInErrors"
    refute query =~ "Ucast"
  end

  test "the threshold form opens on a malformed stored threshold with its usable values" do
    valid = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24}

    for {stored, comparison, value} <- [
          {valid, "gt", 24},
          {"gt 5", "", ""},
          {["gt", 5], "", ""},
          {%{valid | "comparison" => %{"op" => "gt"}}, "", 24},
          {%{valid | "value" => %{"limit" => 24}}, "gt", ""},
          {%{valid | "value" => "24oops"}, "gt", ""},
          {%{valid | "value" => " 500.5 "}, "gt", 500.5},
          {Map.merge(valid, %{"event" => "critical", "alert" => "on"}), "gt", 24}
        ] do
      assigns = %{
        __changed__: %{},
        settings_unread?: false,
        metric_source: :snmp,
        interface: %{},
        settings: %{metrics_selected: ["ifInErrors"], metric_thresholds: %{"ifInErrors" => stored}}
      }

      socket = MetricThresholdForm.open(%Socket{assigns: assigns}, "ifInErrors")

      form = socket.assigns.metric_form

      assert {stored, form[:comparison].value, form[:value].value, form[:event_severity].value} ==
               {stored, comparison, value, "warning"}
    end
  end

  test "the threshold form shows an unsupported flag as off and an unsupported type as absolute" do
    open = fn metric, stored, interface ->
      assigns = %{
        __changed__: %{},
        settings_unread?: false,
        metric_source: :snmp,
        interface: interface,
        settings: %{metrics_selected: [metric], metric_thresholds: %{metric => stored}}
      }

      socket = MetricThresholdForm.open(%Socket{assigns: assigns}, metric)

      form = socket.assigns.metric_form
      {form[:enabled].value, form[:alert_enabled].value, form[:threshold_type].value}
    end

    for {flag, on?} <- [{true, true}, {"true", true}, {false, false}, {0, false}, {[], false}, {%{}, false}] do
      stored = %{"enabled" => flag, "threshold_type" => 5, "alert" => %{"enabled" => flag}}
      assert {flag, open.("ifInErrors", stored, %{})} == {flag, {on?, on?, "absolute"}}
    end

    assert {true, false, "percentage"} = open.("ifInOctets", nil, %{"speed_bps" => 0, "if_speed" => 8_000})
    assert {true, false, "absolute"} = open.("ifInOctets", nil, %{"speed_bps" => 0, "if_speed" => 0})
  end

  test "a browser submits an unchanged threshold form with the values it opened with" do
    plain = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24}
    alert = &Map.put(plain, "alert", &1)

    for stored <- [
          plain,
          alert.(%{"enabled" => true, "severity" => "critical", "title" => "Synthetic"}),
          alert.(%{"severity" => "major"}),
          alert.(%{"severity" => []}),
          alert.(%{"severity" => %{}}),
          alert.(%{"severity" => ""}),
          alert.(%{"severity" => true}),
          alert.(%{"title" => true, "description" => false}),
          alert.(%{
            "threshold" => "+2",
            "window_seconds" => "+120",
            "cooldown_seconds" => [],
            "renotify_seconds" => "9x"
          }),
          %{plain | "comparison" => true},
          Map.merge(plain, %{"duration_seconds" => "120s", "event" => %{"severity" => [], "message" => true}})
        ] do
      socket = open_threshold_form(stored)
      page = rendered_page(socket)

      for {field, shown} <- socket.assigns.metric_form.params, field not in ~w(enabled alert_enabled threshold_type) do
        assert {stored, field, browser_value(page, field)} == {stored, field, to_string(shown)}
      end
    end
  end

  test "a browser accepts the stored numbers the rules accept, also beside another edit" do
    plain = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 500.5}
    alert = &Map.put(plain, "alert", Map.put(&1, "enabled", true))

    for {stored, rejected} <- [
          {plain, []},
          {%{plain | "threshold_type" => "percentage", "value" => 12.5}, []},
          {%{plain | "threshold_type" => "percentage", "value" => "0.1"}, []},
          {alert.(%{"window_seconds" => 30, "cooldown_seconds" => 0, "renotify_seconds" => 0}), []},
          {alert.(%{"window_seconds" => "90", "cooldown_seconds" => "7", "renotify_seconds" => "61"}), []},
          {alert.(%{"threshold" => 0, "window_seconds" => 0}), ["alert_threshold", "alert_window_seconds"]}
        ] do
      socket = open_threshold_form(stored)
      assert {stored, rejected_fields(rendered_page(socket))} == {stored, rejected}

      edited = Map.put(socket.assigns.metric_form.params, "event_message", "Synthetic")
      {:noreply, socket} = Show.handle_event("update_threshold_form", %{"metric" => edited}, socket)
      page = rendered_page(socket)

      assert browser_value(page, "event_message") == "Synthetic"
      assert {stored, rejected_fields(page)} == {stored, rejected}
    end
  end

  test "the threshold form opens with the duration the evaluator waits for" do
    for {stored, seconds} <- [{120, 120}, {"120s", 120}, {"+5", 5}, {"soon", 0}, {nil, 0}] do
      config = %{"comparison" => "gt", "value" => 24, "duration_seconds" => stored}

      assigns = %{
        __changed__: %{},
        settings_unread?: false,
        metric_source: :snmp,
        interface: %{},
        settings: %{metrics_selected: ["ifInErrors"], metric_thresholds: %{"ifInErrors" => config}}
      }

      socket = MetricThresholdForm.open(%Socket{assigns: assigns}, "ifInErrors")

      assert {stored, socket.assigns.metric_form[:duration_seconds].value} == {stored, seconds}
    end
  end

  test "a submitted number that its field cannot hold is rejected" do
    socket = open_threshold_form(%{"threshold_type" => "absolute", "comparison" => "gt", "value" => 24})

    for {field, text, message} <- [
          {"value", "24oops", "Threshold value must be a number."},
          {"duration_seconds", "120s", "Duration must be a whole number of at least 0."},
          {"duration_seconds", "-5", "Duration must be a whole number of at least 0."},
          {"alert_threshold", "1.5", "Event count must be a whole number of at least 1."},
          {"alert_window_seconds", "0", "Window must be a whole number of at least 1."},
          {"alert_cooldown_seconds", "1e-1", "Cooldown must be a whole number of at least 0."},
          {"alert_renotify_seconds", "soon", "Renotify must be a whole number of at least 0."}
        ] do
      params = Map.put(socket.assigns.metric_form.params, field, text)
      assert {field, text, MetricThresholdForm.submitted_numbers(params)} == {field, text, {:invalid, message}}
    end
  end

  defp open_threshold_form(stored) do
    {:ok, socket} = Show.mount(%{}, %{}, %Socket{})

    socket
    |> Phoenix.Component.assign(
      loading: false,
      can_update_devices: true,
      device_uid: "node-a",
      interface_uid: "ifindex:38",
      current_scope: nil,
      interface: %{"if_name" => "port38", "speed_bps" => 8_000},
      settings: %{metrics_selected: ["ifInOctets"], metric_thresholds: %{"ifInOctets" => stored}}
    )
    |> MetricThresholdForm.open("ifInOctets")
  end

  defp rendered_page(socket) do
    socket.assigns
    |> Map.put(:flash, %{})
    |> Show.render()
    |> Phoenix.LiveViewTest.rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp rejected_fields(page) do
    for control <- LazyHTML.query(page, "#metric-settings-form input[type='number']"),
        [name] = LazyHTML.attribute(control, "name"),
        [_, field] = Regex.run(~r/\[(.+)\]/, name),
        {value, ""} <- [Float.parse(browser_value(page, field))],
        [min, max, step] = Enum.map(~w(min max step), &number_attribute(control, &1)),
        value < (min || value) or value > (max || value) or off_step?(value - (min || value), step) do
      field
    end
  end

  defp off_step?(_distance, "any"), do: false
  defp off_step?(distance, step), do: :math.fmod(distance, step || 1) != 0

  defp number_attribute(control, name) do
    case LazyHTML.attribute(control, name) do
      [] -> nil
      ["any"] -> "any"
      [value] -> value |> Float.parse() |> elem(0)
    end
  end

  defp browser_value(page, field) do
    control = LazyHTML.query(page, "#metric-settings-form [name='metric[#{field}]']")
    selected = LazyHTML.query(control, "option[selected]")

    case {LazyHTML.tag(control), LazyHTML.attribute(control, "type")} do
      {["select"], _} ->
        options = if Enum.empty?(selected), do: LazyHTML.query(control, "option"), else: selected
        options |> LazyHTML.attribute("value") |> hd()

      {["input"], ["number"]} ->
        value = control |> LazyHTML.attribute("value") |> Enum.join()
        if value =~ ~r/\A-?(\d+|\d*\.\d+)([eE][-+]?\d+)?\z/, do: value, else: ""

      {["input"], _} ->
        control |> LazyHTML.attribute("value") |> Enum.join()
    end
  end

  test "an empty or unavailable host selection never requests a counter" do
    assert is_nil(MetricsQuery.build_counter_query("node-d", 41, [], :sysmon))
    assert is_nil(MetricsQuery.build_counter_query("node-d", 41, ["ifInUcastPkts"], :sysmon))
  end

  test "a catalog of JSON strings offers its metrics under the source it selects" do
    row = %{
      "if_index" => 81,
      "metadata" => %{"source" => "sysmon"},
      "available_metrics" => [~s({"name":"ifInErrors","oid":"1.3.6.1.2.1.2.2.1.14"}), %{"name" => "ifOutErrors"}]
    }

    assert MetricsQuery.source(row) == :snmp
    assert Enum.map(MetricsQuery.available_metrics(row, :snmp), & &1["name"]) == ["ifInErrors", "ifOutErrors"]
  end

  test "a Sysmon selection inherits the SNMP choice until it is set" do
    inherit = fn enabled, names ->
      MetricsQuery.selection(%{metrics_enabled: enabled, metrics_selected: names}, :sysmon)
    end

    assert inherit.(true, ["ifHCInOctets", "ifInErrors"]) == ["network.bytes_recv"]
    assert inherit.(true, []) == ["network.bytes_recv", "network.bytes_sent"]
    assert inherit.(true, ["ifInErrors"]) == []
    assert inherit.(false, []) == []

    set = %{metrics_enabled: true, metrics_selected: ["ifInOctets"], sysmon_metrics_selected: []}
    assert MetricsQuery.selection(set, :sysmon) == []
    refute MetricsQuery.enabled?(set, :sysmon)
    assert MetricsQuery.selection(set, :snmp) == ["ifInOctets"]
    assert MetricsQuery.enabled?(set, :snmp)
  end

  test "an SNMP edit keeps stored Sysmon counters it does not show, until collection is off" do
    stored = %{metrics_enabled: true, metrics_selected: ["ifInErrors", "network.packets_recv"]}

    assert MetricsQuery.selection(stored, :snmp) == ["ifInErrors"]

    assert MetricsQuery.selection_attrs(["ifInErrors", "ifOutErrors"], :snmp, stored) ==
             %{metrics_enabled: true, metrics_selected: ["ifInErrors", "ifOutErrors", "network.packets_recv"]}

    assert MetricsQuery.selection_attrs([], :snmp, stored) == %{metrics_enabled: false, metrics_selected: []}

    assert MetricsQuery.selection_attrs(["ifInErrors"], :snmp, nil) ==
             %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}
  end

  test "a Sysmon selection stored with a repeated counter is read once, in its stored order" do
    names = ["network.packets_recv", "network.bytes_sent", "network.packets_recv"]
    set = %{metrics_enabled: true, metrics_selected: ["ifInErrors"], sysmon_metrics_selected: names}

    assert MetricsQuery.selection(set, :sysmon) == ["network.packets_recv", "network.bytes_sent"]
    assert MetricsQuery.selection(set, :snmp) == ["ifInErrors"]
  end

  test "a Sysmon selection does not depend on SNMP collection being on" do
    set = %{metrics_enabled: false, metrics_selected: [], sysmon_metrics_selected: ["network.packets_sent"]}
    assert MetricsQuery.enabled?(set, :sysmon)
    refute MetricsQuery.enabled?(set, :snmp)
  end

  test "sizes the bucket to the window so a chart is not sent points it cannot draw" do
    query =
      MetricsQuery.build_snmp_counter_query("device-1", 7, [
        "ifOutOctets",
        "ifInOctets",
        "ifInErrors"
      ])

    assert query =~ ~s(in:snmp_metrics)
    assert query =~ ~s(device_id:"device-1")
    assert query =~ "if_index:7"
    assert query =~ ~s(metric_name:["ifHCInOctets","ifHCOutOctets","ifInErrors","ifInOctets","ifOutOctets"])
    assert query =~ "time:last_24h"
    assert query =~ "bucket:5m"
    assert query =~ "agg:rate"
    assert query =~ "series:metric_name"
    assert query =~ "limit:7200"
  end

  test "follows the window and still honours an explicit bucket" do
    build = &MetricsQuery.build_snmp_counter_query("device-1", 7, ["ifInOctets"], &1)

    assert build.(time_range: "last_1h") =~ "bucket:15s"
    assert build.(time_range: "last_7d") =~ "bucket:1h"
    assert build.(time_range: "[2025-01-01T00:00:00Z,2025-01-31T00:00:00Z]") =~ "bucket:6h"
    assert build.(time_range: "last_24h", bucket: "1m") =~ "bucket:1m"
    assert build.(time_range: "last_24h", bucket: nil) =~ "bucket:5m"
  end

  test "sizes row limit from unique selected metrics including 64-bit aliases" do
    assert MetricsQuery.row_limit(["ifInOctets", "ifInOctets", "ifOutOctets"]) == 5_760
    assert MetricsQuery.row_limit(Enum.map(1..12, &"metric#{&1}")) == 17_280
  end

  test "escapes query values and omits empty metric filter" do
    query = MetricsQuery.build_snmp_counter_query(~s(device"\\1), 3, [nil, "", "Unknown"])

    assert query =~ ~s(device_id:"device\\"\\\\1")
    assert query =~ "bucket:5m"
    assert query =~ "limit:3600"
    refute query =~ "metric_name:"
  end

  test "gNMI counter and gauge queries preserve slash-containing interface names and omit if_index" do
    counter_query =
      MetricsQuery.build_gnmi_counter_query(
        "sr:synth-leaf-01",
        "Ethernet1/1",
        ["gnmi.interface.in_octets", "gnmi.interface.mtu"],
        time_range: "last_1h"
      )

    assert counter_query =~ ~s(in:gnmi_metrics device_id:"sr:synth-leaf-01" interface:"Ethernet1/1")
    assert counter_query =~ ~s(metric_name:["gnmi.interface.in_octets"])
    assert counter_query =~ "bucket:15s agg:rate series:metric_name"
    refute counter_query =~ "if_index:"
    refute counter_query =~ "gnmi.interface.mtu"

    gauge_query =
      MetricsQuery.build_gnmi_gauge_query(
        "sr:synth-leaf-01",
        "Ethernet1/1",
        ["gnmi.interface.mtu", "gnmi.interface.in_octets"]
      )

    assert gauge_query =~ ~s(in:gnmi_metrics device_id:"sr:synth-leaf-01" interface:"Ethernet1/1")
    assert gauge_query =~ ~s(metric_name:["gnmi.interface.mtu"])
    assert gauge_query =~ "agg:avg"
  end

  test "compute_counter_rates suppresses negative counter resets and insert_gap_discontinuities marks missed polls" do
    t0 = ~U[2026-01-01 00:00:00Z]
    t1 = ~U[2026-01-01 00:00:30Z]
    t2 = ~U[2026-01-01 00:01:00Z]
    t3 = ~U[2026-01-01 00:01:30Z]
    t4 = ~U[2026-01-01 00:05:30Z]

    rates =
      MetricsQuery.compute_counter_rates([
        {t0, 1_000.0},
        {t1, 4_000.0},
        # Counter reset (new value < prior value)
        {t2, 500.0},
        {t3, 3_500.0},
        # Staleness gap > default max_gap_seconds (120s)
        {t4, 9_500.0}
      ])

    assert [{^t1, 100.0}, {^t2, nil}, {^t3, 100.0}, {^t4, nil}] = rates

    gapped = MetricsQuery.insert_gap_discontinuities(rates, 30)
    assert Enum.any?(gapped, fn {_ts, val} -> is_nil(val) end)
    # Gap between t3 (00:01:30) and t4 (00:05:30) is 240s > 30s -> inserts discontinuity point before t4
    gap_markers = Enum.filter(gapped, fn {ts, val} -> is_nil(val) and ts > t3 and ts < t4 end)
    assert length(gap_markers) == 1
  end

  test "link_utilization_pct rejects zero/missing speeds and computes percentage for trustworthy speed" do
    assert is_nil(MetricsQuery.link_utilization_pct(1_000_000.0, %{"speed_bps" => 0}))
    assert is_nil(MetricsQuery.link_utilization_pct(1_000_000.0, %{}))
    # 10 Gbps = 1.25e9 bytes/sec; 6.25e8 bytes/sec = 50.0%
    assert MetricsQuery.link_utilization_pct(625_000_000.0, %{"speed_bps" => 10_000_000_000}) == 50.0
  end

  test "extract_latest_mtu returns latest numeric MTU sample" do
    samples = [
      {~U[2026-01-01 00:01:00Z], 1500},
      {~U[2026-01-01 00:02:00Z], 9216}
    ]

    assert MetricsQuery.extract_latest_mtu(samples) == 9216
    assert is_nil(MetricsQuery.extract_latest_mtu([]))
  end
end
