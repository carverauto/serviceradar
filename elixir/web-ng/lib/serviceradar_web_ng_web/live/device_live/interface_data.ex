defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceData do
  @moduledoc false

  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.AgentConfig.DependencyResolvers
  alias ServiceRadar.Analytics.StarRocks.MetricConsumers
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Devices.OpticalAndHardware
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsPanels
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery

  require Logger

  @interfaces_limit 200
  @gnmi_summary_limit 500
  @gnmi_single_interface_summary_limit 50
  @gnmi_auto_preview_limit 4
  @snmp_presence_window "last_24h"
  @metrics_query_concurrency 5
  @gnmi_panel_concurrency 5
  @metrics_query_timeout_ms 15_000
  # Give the outer interface stream headroom over the inner panel stream so a
  # single timed-out panel degrades cleanly without dropping healthy siblings.
  @interface_task_timeout_ms @metrics_query_timeout_ms + 1_000

  def load_interfaces(srql_module, device_uid, scope) do
    query = QueryData.default_interfaces_query(device_uid)

    [interfaces_result, gnmi_result] =
      run_parallel(
        [
          fn -> srql_module.query(query, %{scope: scope}) end,
          fn -> load_gnmi_interface_summaries(srql_module, device_uid, scope) end
        ],
        & &1.(),
        max_concurrency: 2,
        timeout: @metrics_query_timeout_ms
      )

    gnmi_by_name =
      case gnmi_result do
        {:ok, map} when is_map(map) -> map
        _ -> %{}
      end

    case interfaces_result do
      {:ok, {:ok, %{"results" => results}}} when is_list(results) and results != [] ->
        merged =
          results
          |> Enum.filter(&is_map/1)
          |> merge_gnmi_interfaces(gnmi_by_name, device_uid)
          |> attach_transceivers(scope, device_uid)

        {merged, nil}

      {:ok, {:ok, %{"results" => []}}} ->
        snmp_rows = load_snmp_derived_interfaces(srql_module, device_uid, scope)

        merged =
          snmp_rows
          |> merge_gnmi_interfaces(gnmi_by_name, device_uid)
          |> attach_transceivers(scope, device_uid)

        {merged, nil}

      {:ok, {:ok, other}} ->
        {[], "unexpected SRQL response: #{inspect(other)}"}

      {:ok, {:error, reason}} ->
        {[], "SRQL error: #{format_error(reason)}"}

      {:exit, reason} ->
        {[], "SRQL error: #{format_error(reason)}"}
    end
  end

  # Inventory list advertises SNMP metrics independently of interface snapshots.
  # A UniFi AP can keep writing ifInOctets while `in:interfaces` has nothing in
  # inventory — still treat that as "this device has interfaces."
  #
  # Presence must not go through `latest:true` / `stats:count()` SRQL. Those
  # compile to DISTINCT ON plus error-metric laterals and, on a busy Repo
  # pool, routinely take the full 15s device-details timeout. EXISTS on the
  # hypertables is milliseconds; SRQL is only a fallback when Repo is down.
  defp attach_transceivers([], _scope, _device_uid), do: []

  defp attach_transceivers(interfaces, scope, device_uid) do
    if Enum.all?(interfaces, &is_map(Map.get(&1, "transceiver"))) do
      interfaces
    else
      %{by_name: by_name, by_index: by_index} =
        OpticalAndHardware.transceivers_by_interface(scope, device_uid)

      if map_size(by_name) == 0 and map_size(by_index) == 0 do
        interfaces
      else
        Enum.map(interfaces, fn iface ->
          if is_map(Map.get(iface, "transceiver")) do
            iface
          else
            tx =
              pick_fresher_transceiver(
                Map.get(by_name, Map.get(iface, "if_name")),
                Map.get(by_index, Map.get(iface, "if_index"))
              )

            if is_map(tx), do: Map.put(iface, "transceiver", tx), else: iface
          end
        end)
      end
    end
  end

  defp pick_fresher_transceiver(nil, b), do: b
  defp pick_fresher_transceiver(a, nil), do: a

  defp pick_fresher_transceiver(a, b) do
    if (b["last_observed_at"] || "") > (a["last_observed_at"] || ""), do: b, else: a
  end

  @interface_probe_count_cap 100

  def has_interfaces?(srql_module, device_uid, scope) do
    probe_interfaces(srql_module, device_uid, scope).has_ifaces
  end

  def probe_interfaces(srql_module, device_uid, scope) do
    case cheap_inventory_count(device_uid) do
      {:ok, count} when count > 0 ->
        %{has_ifaces: true, count: count}

      {:ok, 0} ->
        has_ifaces =
          cheap_or_srql_snmp_present?(srql_module, device_uid, scope) or
            cheap_or_srql_gnmi_present?(srql_module, device_uid, scope)

        %{has_ifaces: has_ifaces, count: nil}

      :error ->
        has_ifaces =
          srql_inventory_present?(srql_module, device_uid, scope) or
            snmp_metrics_present?(srql_module, device_uid, scope) or
            gnmi_metrics_present?(srql_module, device_uid, scope)

        %{has_ifaces: has_ifaces, count: nil}
    end
  end

  def filter_interfaces_for_display(interfaces, device_row) when is_list(interfaces) and is_map(device_row) do
    if switch_device?(device_row) do
      front_panel = Enum.filter(interfaces, &front_panel_switch_interface?/1)

      # Keep the full list unless we found a meaningful front-panel subset.
      if length(front_panel) >= 8 and length(front_panel) < length(interfaces) do
        Enum.sort_by(front_panel, &Map.get(&1, "if_index"))
      else
        interfaces
      end
    else
      interfaces
    end
  end

  def filter_interfaces_for_display(interfaces, _device_row), do: interfaces

  def load_interface_settings(_scope, nil), do: empty_interface_settings()

  def load_interface_settings(scope, device_uid) do
    case InterfaceSettings.list_by_device(device_uid, scope: scope) do
      {:ok, settings} ->
        by_uid = Map.new(settings, &{&1.interface_uid, &1})

        favorited =
          settings
          |> Enum.filter(& &1.favorited)
          |> MapSet.new(& &1.interface_uid)

        %{favorited: favorited, by_uid: by_uid}

      {:error, _reason} ->
        unread_interface_settings()
    end
  end

  def empty_interface_settings do
    %{favorited: MapSet.new(), by_uid: %{}}
  end

  @doc "The result of a failed settings read. Its rows reject metric changes until a read succeeds."
  def unread_interface_settings, do: %{favorited: MapSet.new(), by_uid: :unread}

  def apply_interface_settings(interfaces, :unread) when is_list(interfaces) do
    Enum.map(interfaces, &Map.merge(&1, %{"metrics_enabled" => false, "settings_unread" => true}))
  end

  def apply_interface_settings(interfaces, settings_by_uid) when is_list(interfaces) do
    Enum.map(interfaces, fn iface ->
      uid = Map.get(iface, "interface_uid")
      iface = Map.delete(iface, "settings_unread")

      case Map.get(settings_by_uid, uid) do
        nil ->
          if MetricsQuery.source(iface) == :gnmi do
            iface
            |> Map.put("metrics_enabled", true)
            |> Map.put("metrics_selected", MetricsQuery.default_metrics(:gnmi))
          else
            iface
          end

        setting ->
          source = MetricsQuery.source(iface)

          iface
          |> Map.put("metrics_enabled", MetricsQuery.enabled?(setting, source))
          |> Map.put("metrics_selected", MetricsQuery.selection(setting, source))
          |> Map.put("favorited", setting.favorited)
          |> Map.put("metric_thresholds", setting.metric_thresholds || %{})
          |> Map.put("threshold_enabled", setting.threshold_enabled)
          |> Map.put("threshold_value", setting.threshold_value)
          |> Map.put("threshold_comparison", setting.threshold_comparison)
          |> Map.put("threshold_metric", setting.threshold_metric)
          |> Map.put("threshold_severity", setting.threshold_severity)
          |> Map.put("internet_egress", setting.internet_egress == true)
          |> Map.put("egress_upstream_asn", setting.egress_upstream_asn)
          |> Map.put("egress_vantage_id", setting.egress_vantage_id)
          |> Map.put("egress_port_speed_mbps", setting.egress_port_speed_mbps)
      end
    end)
  end

  def apply_interface_settings(interfaces, _settings_by_uid), do: interfaces

  def settings_unread?(interfaces), do: Enum.any?(interfaces, &(&1["settings_unread"] == true))

  def metrics_enabled_uids(interfaces) do
    for %{"interface_uid" => uid, "metrics_enabled" => true} <- interfaces, into: MapSet.new(), do: uid
  end

  def gnmi_charts_active?(interfaces, favorited \\ MapSet.new())

  def gnmi_charts_active?(interfaces, favorited) when is_list(interfaces) do
    favorited_set = normalize_uid_set(favorited)

    displayed =
      if MapSet.size(favorited_set) == 0 do
        interfaces
      else
        Enum.filter(interfaces, &selected_favorite_interface?(&1, favorited_set))
      end

    Enum.any?(displayed, &(MetricsQuery.source(&1) == :gnmi and Map.get(&1, "metrics_enabled") != false))
  end

  def gnmi_charts_active?(_interfaces, _favorited), do: false

  def load_interface_metrics(srql_module, device_uid, favorited, metrics_enabled, interfaces, scope, opts \\ []) do
    favorited_set = normalize_uid_set(favorited)

    if MapSet.size(favorited_set) == 0 do
      gnmi_interfaces =
        interfaces
        |> List.wrap()
        |> Enum.filter(&(MetricsQuery.gnmi?(&1) and Map.get(&1, "metrics_enabled") != false))

      if gnmi_interfaces == [] do
        %{
          has_favorited: false,
          has_gnmi: false,
          panels: [],
          gnmi_extra_panels: [],
          gnmi_gauges: [],
          error: nil,
          favorited_count: 0,
          action: nil
        }
      else
        preview_uids =
          gnmi_interfaces
          |> Enum.take(@gnmi_auto_preview_limit)
          |> Enum.map(&Map.get(&1, "interface_uid"))
          |> Enum.filter(&is_binary/1)
          |> MapSet.new()

        srql_module
        |> build_favorited_interface_metrics(
          device_uid,
          preview_uids,
          metrics_enabled,
          gnmi_interfaces,
          scope,
          0,
          opts
        )
        |> Map.put(:gnmi_auto_preview, true)
        |> Map.put(:gnmi_interface_count, length(gnmi_interfaces))
      end
    else
      total_favorited = MapSet.size(favorited_set)

      build_favorited_interface_metrics(
        srql_module,
        device_uid,
        favorited_set,
        metrics_enabled,
        interfaces,
        scope,
        total_favorited,
        opts
      )
    end
  end

  defp normalize_uid_set(%MapSet{} = set), do: set
  defp normalize_uid_set(list) when is_list(list), do: MapSet.new(list)
  defp normalize_uid_set(_), do: MapSet.new()

  def load_interface_metric_section(srql_module, device_uid, interface_ref, interfaces, scope, opts \\ []) do
    with if_index when is_integer(if_index) <- interface_if_index(interface_ref),
         %{} = iface <-
           interface_for_ref(interfaces, interface_ref, if_index) ||
             load_indexed_interface(srql_module, device_uid, if_index, scope) do
      query_interface_metric_panels(srql_module, device_uid, iface, scope, opts)
    else
      _ -> nil
    end
  end

  defp load_indexed_interface(srql_module, device_uid, if_index, scope) do
    query =
      ~s(in:interfaces device_id:"#{escape_value(device_uid)}" if_index:#{if_index} latest:true sort:timestamp:desc limit:1)

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [%{} = iface | _]}} ->
        settings = load_interface_settings(scope, device_uid)
        [iface] = apply_interface_settings([iface], settings.by_uid)
        iface

      {:ok, %{"results" => []}} ->
        normalize_metric_interface(if_index)

      _ ->
        nil
    end
  end

  def upsert_interface_setting(_scope, nil, _interface_uid, _attrs), do: {:error, :no_device}
  def upsert_interface_setting(_scope, _device_uid, nil, _attrs), do: {:error, :no_interface}

  def upsert_interface_setting(scope, device_uid, interface_uid, attrs, opts \\ []) do
    InterfaceSettings.upsert(device_uid, interface_uid, attrs, scope: scope, context: Map.new(opts))
  end

  def upsert_favorite_setting(scope, device_uid, interface_uid, favorited, source) do
    existing =
      if source == :gnmi do
        case InterfaceSettings.get_by_interface(device_uid, interface_uid,
               scope: scope,
               not_found_error?: false
             ) do
          {:ok, settings} -> settings
          {:error, _} -> :error
        end
      end

    case existing do
      :error ->
        {:error, :settings_unavailable}

      nil when source == :gnmi ->
        attrs =
          :gnmi
          |> MetricsQuery.default_metrics()
          |> MetricsQuery.selection_attrs(:gnmi)
          |> Map.put(:favorited, favorited)

        upsert_interface_setting(scope, device_uid, interface_uid, attrs,
          metric_source: :gnmi,
          skip_snmp_config_invalidation: true
        )

      _ ->
        upsert_interface_setting(scope, device_uid, interface_uid, %{favorited: favorited})
    end
  end

  def bulk_update_favorites(scope, device_uid, selected_uids, favorited, current_favorites, sources \\ %{}) do
    results =
      selected_uids
      |> MapSet.to_list()
      |> Enum.map(fn uid ->
        case upsert_favorite_setting(scope, device_uid, uid, favorited, Map.get(sources, uid)) do
          {:ok, _} -> {:ok, uid}
          {:error, _} -> {:error, uid}
        end
      end)

    success_count = Enum.count(results, fn {status, _} -> status == :ok end)

    successful_uids =
      results
      |> Enum.filter(fn {status, _} -> status == :ok end)
      |> MapSet.new(fn {_, uid} -> uid end)

    new_favorites =
      if favorited do
        MapSet.union(current_favorites, successful_uids)
      else
        MapSet.difference(current_favorites, successful_uids)
      end

    {success_count, new_favorites}
  end

  @doc "The metric source shown to the operator for each interface."
  def metric_sources(interfaces) do
    for %{"interface_uid" => uid} = iface <- interfaces, into: %{}, do: {uid, MetricsQuery.source(iface)}
  end

  @doc """
  Whether a row accepts a metrics change. Every save needs an inventory row. SNMP also
  needs a discovered counter to poll, unless collection is on and is being turned off.
  """
  def metrics_editable?(%{"inferred_from_metrics" => true}, _enable?), do: false
  def metrics_editable?(%{"inferred_from_gnmi" => true}, _enable?), do: true

  def metrics_editable?(iface, enable?),
    do:
      (not enable? and iface["metrics_enabled"] == true) or MetricsQuery.source(iface) in [:sysmon, :gnmi] or
        InterfaceMetrics.pollable_names(iface["available_metrics"]) != []

  def metrics_editable_uids(interfaces, enable?) do
    for %{"interface_uid" => uid} = iface <- interfaces, metrics_editable?(iface, enable?), into: MapSet.new(), do: uid
  end

  @doc "What to do about an interface whose SNMP counters were never discovered."
  def discovery_guidance,
    do: "No SNMP counters were reported for this interface. Check SNMP access and run interface discovery."

  @doc "Saves the selected rows that have a displayed source in `sources`."
  def bulk_update_metrics(scope, device_uid, selected_uids, metrics_enabled, sources) do
    rows = for uid <- selected_uids, source = sources[uid], do: {uid, metrics_enabled, source}
    persist_metrics_rows(scope, device_uid, rows)
  end

  @doc """
  Persists every interface metric change, then invalidates SNMP config once if any
  SNMP row was saved.

  Each row is `{interface_uid, enabled?, source}`, where `source` is the metric source
  the operator was shown. `persist` is `fun(scope, device_uid, interface_uid, enabled?, source)`.
  Bulk enable and bulk edit both go through here so a 50-interface save does not
  rebuild agent config once per row.
  """
  def persist_metrics_rows(scope, device_uid, rows, persist \\ &save_metrics_row/5) when is_function(persist, 5) do
    saved =
      for {interface_uid, enabled?, source} <- rows,
          {:ok, settings} <- [persist.(scope, device_uid, interface_uid, enabled?, source)],
          do: {source, settings}

    case for({:snmp, settings} <- saved, do: settings) do
      [] -> :ok
      snmp -> ConfigServer.invalidate(:snmp, batch_scope(device_uid, snmp))
    end

    length(saved)
  end

  # Discovery can change the device's hosts during the saves, so the pollers of every
  # written profile are named beside the device's own consumers.
  defp batch_scope(device_uid, saved) do
    profiles =
      for %{__metadata__: %{snmp_config_profile_id: id}} when is_binary(id) <- saved, uniq: true, do: id

    Enum.reduce_while(profiles, MapSet.new([{:device, device_uid}]), fn id, scope ->
      case DependencyResolvers.snmp_target_agents(%{snmp_profile_id: id}) do
        :all_online -> {:halt, :all_online}
        agents -> {:cont, MapSet.union(scope, MapSet.new(agents, &{:agent, &1}))}
      end
    end)
  end

  defp save_metrics_row(scope, device_uid, interface_uid, enabled?, source) do
    opts = [scope: scope, not_found_error?: false]

    attrs =
      if enabled?,
        do: device_uid |> InterfaceSettings.get_by_interface(interface_uid, opts) |> enabled_attrs(source),
        else: {:ok, MetricsQuery.selection_attrs([], source)}

    with {:ok, attrs} <- attrs do
      upsert_interface_setting(scope, device_uid, interface_uid, attrs,
        skip_snmp_config_invalidation: true,
        metric_source: source
      )
    end
  end

  @doc """
  The settings that enable a source after a settings lookup: the stored choice, or the
  source defaults when nothing is stored. A stored SNMP selection is left out, so the
  save keeps it whole. SNMP defaults depend on what discovery found, so the save picks
  them. A failed lookup stays an error, so defaults never replace a choice that could
  not be read.
  """
  def enabled_attrs({:ok, settings}, source) do
    case {MetricsQuery.selection(settings, source), source} do
      {[], :snmp} -> {:ok, %{metrics_enabled: true, metrics_selected: []}}
      {[], :sysmon} -> {:ok, :sysmon |> MetricsQuery.default_metrics() |> MetricsQuery.selection_attrs(:sysmon)}
      {[], :gnmi} -> {:ok, :gnmi |> MetricsQuery.default_metrics() |> MetricsQuery.selection_attrs(:gnmi)}
      {_stored, :snmp} -> {:ok, %{metrics_enabled: true}}
      {stored, :sysmon} -> {:ok, MetricsQuery.selection_attrs(stored, :sysmon)}
      {stored, :gnmi} -> {:ok, MetricsQuery.selection_attrs(stored, :gnmi)}
    end
  end

  def enabled_attrs({:error, _reason} = error, _source), do: error

  def bulk_update_tags(scope, device_uid, selected_uids, tags) do
    selected_uids
    |> MapSet.to_list()
    |> Enum.map(fn uid ->
      with {:ok, settings} <-
             InterfaceSettings.get_by_interface(device_uid, uid, scope: scope, not_found_error?: false),
           existing_tags = (settings && settings.tags) || [],
           {:ok, _} <-
             upsert_interface_setting(scope, device_uid, uid, %{tags: Enum.uniq(existing_tags ++ tags)}) do
        :ok
      end
    end)
    |> Enum.count(&(&1 == :ok))
  end

  def bulk_update_internet_egress(scope, device_uid, selected_uids, internet_egress) when is_boolean(internet_egress) do
    selected_uids
    |> MapSet.to_list()
    |> Enum.map(fn uid ->
      case upsert_interface_setting(
             scope,
             device_uid,
             uid,
             %{internet_egress: internet_egress},
             skip_snmp_config_invalidation: true
           ) do
        {:ok, _} -> :ok
        {:error, _} -> :error
      end
    end)
    |> Enum.count(&(&1 == :ok))
  end

  def parse_tags(tags_string) when is_binary(tags_string) do
    tags_string
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def parse_tags(_), do: []

  defp switch_device?(device_row) when is_map(device_row) do
    type =
      device_row
      |> Map.get("type", "")
      |> to_string()
      |> String.downcase()
      |> String.trim()

    type_id = Map.get(device_row, "type_id")
    type in ["switch", "l2 switch"] or type_id == 10
  end

  defp front_panel_switch_interface?(iface) when is_map(iface) do
    if_index = Map.get(iface, "if_index")
    if_name = normalize_interface_label(Map.get(iface, "if_name"))
    if_descr = normalize_interface_label(Map.get(iface, "if_descr"))

    is_integer(if_index) and if_index > 0 and if_index <= 256 and
      (numeric_port_label?(if_name) or numeric_port_label?(if_descr))
  end

  defp front_panel_switch_interface?(_), do: false

  defp normalize_interface_label(nil), do: ""

  defp normalize_interface_label(value) do
    value
    |> to_string()
    |> String.trim()
  end

  defp numeric_port_label?(label) when is_binary(label) do
    label != "" and String.match?(label, ~r/^(?:port\s*)?\d+$/i)
  end

  # A favorite always has names to query, even before collection is enabled. Hidden
  # Sysmon charts are excluded by their flag, not by an empty selection.
  defp favorite_metrics(names, source) do
    case MetricsQuery.selected_metrics(names, source) do
      [] -> MetricsQuery.default_metrics(source)
      selected -> selected
    end
  end

  defp selected_favorite_interface?(iface, favorited_set) do
    if_index = Map.get(iface, "if_index")
    source = MetricsQuery.source(iface)
    uid = Map.get(iface, "interface_uid")

    (source == :gnmi and is_binary(uid) and MapSet.member?(favorited_set, uid)) or
      (is_integer(if_index) and favorited_interface?(favorited_set, uid, if_index))
  end

  defp build_favorited_interface_metrics(
         srql_module,
         device_uid,
         favorited_uids,
         metrics_enabled_uids,
         interfaces,
         scope,
         total_favorited,
         opts
       ) do
    enabled_favorited = MapSet.intersection(favorited_uids, metrics_enabled_uids)

    favorited_interfaces =
      interfaces
      |> Enum.filter(&selected_favorite_interface?(&1, favorited_uids))
      |> Enum.map(fn iface ->
        if_speed_bps = InterfaceMetrics.link_speed_bps(iface)
        if_speed_bytes_per_sec = if is_number(if_speed_bps), do: if_speed_bps / 8
        source = MetricsQuery.source(iface)
        if_index = Map.get(iface, "if_index")
        iface_name = Map.get(iface, "if_name") || Map.get(iface, "if_descr") || "Interface #{if_index}"

        %{
          source: source,
          hidden: Map.get(iface, "metrics_enabled") == false,
          collectable: metrics_editable?(iface, true),
          enabled:
            (source == :gnmi and MapSet.member?(enabled_favorited, Map.get(iface, "interface_uid"))) or
              (is_integer(if_index) and
                 favorited_interface?(enabled_favorited, Map.get(iface, "interface_uid"), if_index)),
          if_index: if_index,
          if_name: iface_name,
          name: iface_name,
          speed_bps: if_speed_bps,
          max_speed_bytes_per_sec: if_speed_bytes_per_sec,
          reference_lines: interface_reference_lines(iface, if_speed_bytes_per_sec),
          metrics_selected: favorite_metrics(Map.get(iface, "metrics_selected") || [], source)
        }
      end)

    if favorited_interfaces == [] do
      %{
        has_favorited: total_favorited > 0,
        has_gnmi: false,
        panels: [],
        gnmi_extra_panels: [],
        gnmi_gauges: [],
        error: nil,
        favorited_count: total_favorited,
        action: nil,
        message:
          "No interface metrics available. Check that the favorited interfaces have an interface index or gNMI interface name."
      }
    else
      {sysmon_favorites, other_favorites} =
        Enum.split_with(favorited_interfaces, &(&1.source == :sysmon))

      {gnmi_favorites, snmp_favorites} =
        Enum.split_with(other_favorites, &(&1.source == :gnmi))

      has_gnmi? = Enum.any?(gnmi_favorites, &(not &1.hidden))

      effective_time_range =
        Keyword.get(opts, :time_range) || if(has_gnmi?, do: "last_1h", else: "last_24h")

      query_opts =
        opts
        |> Keyword.take([:bucket])
        |> Keyword.put(:time_range, effective_time_range)
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      {all_panels, gnmi_extra_panels, gnmi_gauges, errors} =
        favorited_interfaces
        |> Enum.reject(&hidden_interface?/1)
        |> run_parallel(
          fn fav_iface ->
            query_interface_metric_panels(srql_module, device_uid, fav_iface, scope, query_opts)
          end,
          max_concurrency: @metrics_query_concurrency,
          timeout: @interface_task_timeout_ms
        )
        |> Enum.reduce({[], [], [], []}, &merge_interface_metric_result/2)

      cond do
        all_panels != [] or gnmi_extra_panels != [] ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: has_gnmi?,
            time_range: effective_time_range,
            panels: all_panels,
            gnmi_extra_panels: gnmi_extra_panels,
            gnmi_gauges: gnmi_gauges,
            error: nil,
            favorited_count: total_favorited,
            action: nil
          }

        errors != [] ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: has_gnmi?,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: "Failed to load metrics: #{Enum.join(Enum.uniq(errors), "; ")}",
            favorited_count: total_favorited,
            action: nil
          }

        snmp_favorites == [] and gnmi_favorites != [] and Enum.all?(gnmi_favorites, & &1.hidden) ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: false,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: nil,
            favorited_count: total_favorited,
            action: :gnmi,
            message: "gNMI charts are hidden. Enable charts on a favorite interface to show its streaming metrics."
          }

        snmp_favorites == [] and gnmi_favorites != [] ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: has_gnmi?,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: gnmi_gauges,
            error: nil,
            favorited_count: total_favorited,
            action: :gnmi,
            message: "No gNMI samples yet for these favorited interfaces in the selected window."
          }

        snmp_favorites == [] and Enum.all?(sysmon_favorites, & &1.hidden) ->
          %{
            has_favorited: true,
            has_gnmi: false,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: nil,
            favorited_count: total_favorited,
            action: :sysmon,
            message: "Sysmon charts are hidden. Select counters on a favorite interface to show its rates."
          }

        snmp_favorites == [] ->
          %{
            has_favorited: true,
            has_gnmi: false,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: nil,
            favorited_count: total_favorited,
            action: :sysmon,
            message: "No samples yet. Check that the agent is reporting Sysmon network counters for these interfaces."
          }

        not Enum.any?(snmp_favorites, &(&1.enabled or &1.collectable)) ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: has_gnmi?,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: nil,
            favorited_count: total_favorited,
            action: :discover,
            message: "No SNMP counters were reported for these favorites. Check SNMP access and run interface discovery."
          }

        not Enum.any?(snmp_favorites, & &1.enabled) ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: has_gnmi?,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: nil,
            favorited_count: total_favorited,
            action: :enable_favorited_metrics,
            message: "SNMP collection is off for these favorites."
          }

        true ->
          %{
            has_favorited: total_favorited > 0,
            has_gnmi: has_gnmi?,
            time_range: effective_time_range,
            panels: [],
            gnmi_extra_panels: [],
            gnmi_gauges: [],
            error: nil,
            favorited_count: total_favorited,
            action: nil,
            message: "No SNMP samples yet. Confirm an agent that can reach this device is assigned the SNMP profile."
          }
      end
    end
  end

  defp hidden_interface?(%{source: source, hidden: true}) when source in [:sysmon, :gnmi], do: true
  defp hidden_interface?(_iface), do: false

  defp merge_interface_metric_result(
         {:ok, {:ok, panels, extra_panels, gauge_info}},
         {panels_acc, extra_acc, gauges_acc, errs}
       ) do
    {panels_acc ++ panels, extra_acc ++ extra_panels, maybe_append_gauge(gauges_acc, gauge_info), errs}
  end

  defp merge_interface_metric_result({:ok, {:ok, panels}}, {panels_acc, extra_acc, gauges_acc, errs}) do
    {panels_acc ++ panels, extra_acc, gauges_acc, errs}
  end

  defp merge_interface_metric_result({:ok, {:empty, _query}}, acc), do: acc

  defp merge_interface_metric_result({:ok, {:error, error}}, {panels_acc, extra_acc, gauges_acc, errs}) do
    {panels_acc, extra_acc, gauges_acc, [error | errs]}
  end

  defp merge_interface_metric_result({:exit, reason}, {panels_acc, extra_acc, gauges_acc, errs}) do
    {panels_acc, extra_acc, gauges_acc, [format_error(reason) | errs]}
  end

  defp run_parallel([], _fun, _opts), do: []

  defp run_parallel(items, fun, opts) when is_function(fun, 1) do
    max_concurrency = Keyword.fetch!(opts, :max_concurrency)
    timeout = Keyword.get(opts, :timeout, @metrics_query_timeout_ms)

    items
    |> Task.async_stream(
      fn item -> safe_task_call(fn -> fun.(item) end) end,
      max_concurrency: max_concurrency,
      ordered: true,
      timeout: timeout,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, reason} -> {:exit, reason}
    end)
  end

  defp safe_task_call(fun) do
    {:ok, fun.()}
  rescue
    error -> {:exit, {:exception, error}}
  catch
    :exit, reason -> {:exit, reason}
    kind, reason -> {:exit, {kind, reason}}
  end

  defp maybe_append_gauge(list, nil), do: list
  defp maybe_append_gauge(list, gauge), do: list ++ [gauge]

  defp query_interface_metric_panels(srql_module, device_uid, fav_iface, scope, opts) do
    normalized = normalize_metric_interface(fav_iface)

    query_opts =
      opts
      |> Keyword.take([:time_range, :bucket])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    case normalized.source do
      :gnmi ->
        gnmi_opts = Keyword.put_new(query_opts, :time_range, "last_1h")
        query_gnmi_interface_panels(srql_module, device_uid, normalized, scope, gnmi_opts)

      source ->
        query =
          MetricsQuery.build_counter_query(
            device_uid,
            normalized.if_index,
            normalized.metrics_selected,
            source,
            query_opts
          )

        fetch_metric_panels(
          srql_module,
          query,
          scope,
          normalized.name,
          normalized.if_index,
          normalized.reference_lines
        )
    end
  end

  defp query_gnmi_interface_panels(srql_module, device_uid, iface, scope, query_opts) do
    iface_name = iface.if_name || iface.name
    selected = List.wrap(iface.metrics_selected)

    counter_query = MetricsQuery.build_gnmi_counter_query(device_uid, iface_name, selected, query_opts)
    mtu_query = MetricsQuery.build_gnmi_gauge_query(device_uid, iface_name, ["gnmi.interface.mtu"], query_opts)

    errors_query =
      MetricsQuery.build_gnmi_errors_query(device_uid, iface_name, Keyword.put(query_opts, :exclude, selected))

    qos_query =
      MetricsQuery.build_gnmi_qos_query(device_uid, iface_name, Keyword.put(query_opts, :exclude, selected))

    optics_query = MetricsQuery.build_gnmi_optics_query(device_uid, iface_name, query_opts)

    [counter_task, errors_task, qos_task, optics_task, mtu_task] =
      run_parallel(
        [
          fn ->
            fetch_gnmi_panels(srql_module, counter_query, scope, "#{iface_name} (gNMI)", iface.reference_lines)
          end,
          fn ->
            fetch_optional_gnmi_panels(
              srql_module,
              errors_query,
              scope,
              "#{iface_name} · Errors & Discards",
              "gnmi-errors-#{iface_name}",
              combine_all_series: true,
              combined_title: "Errors & Discards"
            )
          end,
          fn ->
            fetch_optional_gnmi_panels(
              srql_module,
              qos_query,
              scope,
              "#{iface_name} · RoCEv2 QoS",
              "gnmi-qos-#{iface_name}"
            )
          end,
          fn ->
            fetch_optional_gnmi_panels(
              srql_module,
              optics_query,
              scope,
              "#{iface_name} · Optics DOM",
              "gnmi-optics-#{iface_name}"
            )
          end,
          fn ->
            fetch_gnmi_mtu(srql_module, mtu_query, scope)
          end
        ],
        & &1.(),
        max_concurrency: @gnmi_panel_concurrency,
        timeout: @metrics_query_timeout_ms
      )

    counter_res =
      case counter_task do
        {:ok, result} ->
          result

        {:exit, reason} ->
          Logger.warning("gNMI counter panel query exited",
            device_uid: device_uid,
            label: "#{iface_name} (gNMI)",
            reason: format_error(reason)
          )

          {:error, format_error(reason)}
      end

    errors_panels = unwrap_optional_gnmi_result(errors_task, device_uid, "#{iface_name} · Errors & Discards", [])
    qos_panels = unwrap_optional_gnmi_result(qos_task, device_uid, "#{iface_name} · RoCEv2 QoS", [])
    optics_panels = unwrap_optional_gnmi_result(optics_task, device_uid, "#{iface_name} · Optics DOM", [])
    mtu = unwrap_optional_gnmi_result(mtu_task, device_uid, "#{iface_name} · MTU", nil)

    extra_panels = errors_panels ++ qos_panels ++ optics_panels

    case counter_res do
      {:ok, panels, latest_bps} ->
        # `in:gnmi_metrics ... agg:rate` returns bits/sec for octet counters, while
        # `MetricsQuery.link_utilization_pct/2` takes bytes/sec.
        latest_bytes_per_sec = if is_number(latest_bps), do: latest_bps / 8.0
        utilization = MetricsQuery.link_utilization_pct(latest_bytes_per_sec, %{speed_bps: iface.speed_bps})

        gauge_info =
          if is_integer(mtu) or is_float(utilization) do
            %{
              interface: iface_name,
              mtu: mtu,
              utilization_pct: utilization,
              speed_bps: iface.speed_bps
            }
          end

        {:ok, panels, extra_panels, gauge_info}

      {:empty, _} when extra_panels != [] or is_integer(mtu) ->
        gauge_info =
          if is_integer(mtu) do
            %{interface: iface_name, mtu: mtu, utilization_pct: nil, speed_bps: iface.speed_bps}
          end

        {:ok, [], extra_panels, gauge_info}

      other ->
        other
    end
  end

  defp unwrap_optional_gnmi_result({:ok, value}, _device_uid, _label, _fallback), do: value

  defp unwrap_optional_gnmi_result({:exit, reason}, device_uid, label, fallback) do
    Logger.warning("gNMI optional panel query exited",
      device_uid: device_uid,
      label: label,
      reason: format_error(reason)
    )

    fallback
  end

  defp fetch_gnmi_panels(_srql_module, nil, _scope, _label, _reference_lines), do: {:empty, nil}

  defp fetch_gnmi_panels(srql_module, query, scope, label, reference_lines) do
    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results} = response} when is_list(results) and results != [] ->
        panels =
          MetricsPanels.from_srql(response,
            chart_mode: :combined,
            interface_label: label,
            max_speed_bytes_per_sec: nil,
            reference_lines: reference_lines
          )

        latest_bps = latest_gnmi_octet_rate(results)
        {:ok, panels, latest_bps}

      {:ok, %{"results" => []}} ->
        {:empty, query}

      {:error, reason} ->
        {:error, format_error(reason)}

      _ ->
        {:empty, query}
    end
  end

  defp fetch_optional_gnmi_panels(srql_module, query, scope, label, id, panel_opts \\ [])

  defp fetch_optional_gnmi_panels(_srql_module, nil, _scope, _label, _id, _panel_opts), do: []

  defp fetch_optional_gnmi_panels(srql_module, query, scope, label, id, panel_opts) do
    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results} = response} when is_list(results) and results != [] ->
        response
        |> MetricsPanels.from_srql(
          id: id,
          chart_mode: :combined,
          interface_label: label,
          max_speed_bytes_per_sec: nil
        )
        |> Enum.map(fn panel ->
          extra_assigns = Map.new(Keyword.take(panel_opts, [:combine_all_series, :combined_title]))
          %{panel | assigns: Map.merge(panel.assigns, extra_assigns)}
        end)

      _ ->
        []
    end
  end

  defp fetch_gnmi_mtu(_srql_module, nil, _scope), do: nil

  defp fetch_gnmi_mtu(srql_module, query, scope) do
    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results}} when is_list(results) ->
        MetricsQuery.extract_latest_mtu(results)

      _ ->
        nil
    end
  end

  defp latest_gnmi_octet_rate(results) when is_list(results) do
    results
    |> Enum.filter(fn row ->
      is_map(row) and
        (row["metric_name"] in ["gnmi.interface.in_octets", "gnmi.interface.out_octets"] or
           row["series"] in ["gnmi.interface.in_octets", "gnmi.interface.out_octets"]) and
        is_number(row["value"]) and row["value"] >= 0
    end)
    |> Enum.sort_by(& &1["timestamp"], :desc)
    |> List.first()
    |> case do
      %{"value" => val} -> val
      _ -> nil
    end
  end

  defp fetch_metric_panels(_, nil, _, _, _, _), do: {:empty, nil}

  defp fetch_metric_panels(srql_module, query, scope, iface_name, if_index, reference_lines) do
    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results} = response} when is_list(results) and results != [] ->
        interface_panels = build_interface_panels(response, iface_name, if_index, reference_lines)
        {:ok, interface_panels}

      {:ok, %{"results" => []}} ->
        {:empty, query}

      {:error, reason} ->
        {:error, format_error(reason)}

      _ ->
        {:empty, query}
    end
  end

  defp normalize_metric_interface(%{if_index: _if_index} = iface) do
    Map.merge(
      %{
        if_name: Map.get(iface, :if_name) || Map.get(iface, :name) || "Interface #{iface.if_index}",
        name: "Interface #{iface.if_index}",
        speed_bps: Map.get(iface, :speed_bps),
        max_speed_bytes_per_sec: nil,
        reference_lines: [],
        metrics_selected: [],
        source: MetricsQuery.source(iface)
      },
      iface
    )
  end

  defp normalize_metric_interface(iface) when is_map(iface) do
    if_speed_bps = InterfaceMetrics.link_speed_bps(iface)
    if_speed_bytes_per_sec = if is_number(if_speed_bps), do: if_speed_bps / 8
    if_index = interface_if_index(iface)
    if_name = Map.get(iface, "if_name") || Map.get(iface, "if_descr") || "Interface #{if_index}"

    %{
      if_index: if_index,
      if_name: if_name,
      name: if_name,
      speed_bps: if_speed_bps,
      max_speed_bytes_per_sec: if_speed_bytes_per_sec,
      reference_lines: interface_reference_lines(iface, if_speed_bytes_per_sec),
      metrics_selected: Map.get(iface, "metrics_selected") || Map.get(iface, :metrics_selected) || [],
      source: MetricsQuery.source(iface)
    }
  end

  defp normalize_metric_interface(if_index) when is_integer(if_index) do
    %{
      if_index: if_index,
      name: "Interface #{if_index}",
      max_speed_bytes_per_sec: nil,
      reference_lines: [],
      metrics_selected: [],
      source: :snmp
    }
  end

  defp interface_for_ref(interfaces, ref, if_index) do
    uid = Map.get(ref, "interface_uid")

    Enum.find(interfaces, &(is_binary(uid) and Map.get(&1, "interface_uid") == uid)) ||
      Enum.find(interfaces, &(interface_if_index(&1) == if_index))
  end

  defp interface_if_index(%{} = row) do
    row
    |> Map.get("if_index", Map.get(row, :if_index))
    |> parse_integer()
  end

  defp interface_if_index(value), do: parse_integer(value)

  defp parse_integer(value) when is_integer(value), do: value

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp parse_integer(_), do: nil

  defp build_interface_panels(srql_response, iface_name, if_index, reference_lines) do
    MetricsPanels.from_srql(srql_response,
      chart_mode: :combined,
      interface_label: "#{iface_name} (ifIndex: #{if_index})",
      max_speed_bytes_per_sec: nil,
      reference_lines: reference_lines
    )
  end

  def interface_reference_lines(interface, max_speed_bytes_per_sec) when is_map(interface) do
    metric_lines =
      interface
      |> Map.get("metric_thresholds", %{})
      |> normalize_metric_thresholds()
      |> Enum.flat_map(fn {metric, config} ->
        reference_line_for_metric(interface, metric, config, max_speed_bytes_per_sec)
      end)

    legacy_lines = legacy_reference_lines(interface, max_speed_bytes_per_sec)

    # NOTE: We intentionally do NOT emit a synthetic "Interface rate" capacity
    # reference line. Folding link capacity (e.g. 125 MB/s) into the chart
    # pinned the y-domain to capacity and squashed real KB/s–Mbps traffic to
    # ~0. Only user-defined thresholds render as reference lines now, so the
    # y-axis auto-scales to the actual data.
    metric_lines ++ legacy_lines
  end

  def interface_reference_lines(_interface, _max_speed_bytes_per_sec), do: []

  defp normalize_metric_thresholds(thresholds) when is_map(thresholds) do
    Map.new(thresholds, fn {metric, config} -> {to_string(metric), config || %{}} end)
  end

  defp normalize_metric_thresholds(_thresholds), do: %{}

  defp reference_line_for_metric(interface, metric, config, max_speed_bytes_per_sec) do
    if InterfaceMetrics.evaluated_threshold?(interface["metrics_selected"], metric, config) do
      case threshold_effective_value(metric, config, max_speed_bytes_per_sec) do
        value when is_number(value) ->
          [
            %{
              value: value,
              label: threshold_label(metric, config),
              severity: InterfaceMetrics.event_severity(config),
              series: metric
            }
          ]

        _ ->
          []
      end
    else
      []
    end
  end

  defp threshold_effective_value(metric, config, max_speed_bytes_per_sec) do
    value = InterfaceMetrics.threshold_number(config_value(config, :value))
    octets? = InterfaceMetrics.octet_counter?(metric)

    case {config_value(config, :threshold_type, "absolute"), octets?, max_speed_bytes_per_sec} do
      {type, true, speed}
      when type in ["percentage", :percentage] and is_number(speed) and is_number(value) and speed > 0 ->
        speed * value / 100.0

      {type, _, _} when type in ["percentage", :percentage] ->
        nil

      {_, _, _} ->
        value * 1.0
    end
  end

  defp threshold_label(metric, config) do
    comparison = config |> config_value(:comparison) |> to_string() |> String.downcase()
    value = config_value(config, :value)

    [metric, comparison_symbol(comparison), value]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(" ", &to_string/1)
  end

  defp legacy_reference_lines(interface, max_speed_bytes_per_sec) do
    if truthy?(Map.get(interface, "threshold_enabled")) do
      metric = legacy_metric_name_for(Map.get(interface, "threshold_metric"))

      config = %{
        "enabled" => true,
        "comparison" => Map.get(interface, "threshold_comparison"),
        "value" => Map.get(interface, "threshold_value"),
        "severity" => Map.get(interface, "threshold_severity")
      }

      reference_line_for_metric(interface, metric, config, max_speed_bytes_per_sec)
    else
      []
    end
  end

  defp legacy_metric_name_for(:bandwidth_in), do: "ifInOctets"
  defp legacy_metric_name_for("bandwidth_in"), do: "ifInOctets"
  defp legacy_metric_name_for(:bandwidth_out), do: "ifOutOctets"
  defp legacy_metric_name_for("bandwidth_out"), do: "ifOutOctets"
  defp legacy_metric_name_for(:errors), do: "ifInErrors"
  defp legacy_metric_name_for("errors"), do: "ifInErrors"
  defp legacy_metric_name_for(:utilization), do: "ifInOctets"
  defp legacy_metric_name_for("utilization"), do: "ifInOctets"
  defp legacy_metric_name_for(other), do: to_string(other)

  defp comparison_symbol("gt"), do: ">"
  defp comparison_symbol("gte"), do: ">="
  defp comparison_symbol("lt"), do: "<"
  defp comparison_symbol("lte"), do: "<="
  defp comparison_symbol("eq"), do: "="
  defp comparison_symbol(value), do: value

  defp config_value(config, key, default \\ nil)

  defp config_value(config, key, default) when is_map(config) do
    cond do
      Map.has_key?(config, key) -> Map.get(config, key)
      Map.has_key?(config, to_string(key)) -> Map.get(config, to_string(key))
      true -> default
    end
  end

  defp config_value(_config, _key, default), do: default

  defp truthy?(value) when value in [true, "true", "1", 1], do: true
  defp truthy?(_value), do: false

  # Capped at @interface_probe_count_cap so large routers never scan beyond what
  # the 99+ nav badge can display while avoiding an extra round-trip.
  defp cheap_inventory_count(device_uid) when is_binary(device_uid) and device_uid != "" do
    interpret_count(fn ->
      Repo.query(
        """
        SELECT COUNT(*)::bigint
        FROM (
          SELECT 1
          FROM platform.discovered_interfaces
          WHERE device_id = $1
          LIMIT $2
        ) sub
        """,
        [device_uid, @interface_probe_count_cap]
      )
    end)
  end

  defp cheap_inventory_count(_device_uid), do: {:ok, 0}

  defp interpret_count(fun) when is_function(fun, 0) do
    case fun.() do
      {:ok, %{rows: [[count]]}} when is_integer(count) and count >= 0 -> {:ok, count}
      {:ok, _other} -> :error
      {:error, _reason} -> :error
    end
  rescue
    _ -> :error
  end

  defp cheap_or_srql_snmp_present?(srql_module, device_uid, scope) do
    case cheap_snmp_present?(device_uid) do
      {:ok, present} -> present
      :error -> snmp_metrics_present?(srql_module, device_uid, scope)
    end
  end

  defp cheap_snmp_present?(device_uid) when is_binary(device_uid) and device_uid != "" do
    MetricConsumers.fetch(
      cnpg: fn ->
        interpret_exists(fn ->
          Repo.query(
            """
            SELECT 1
            FROM platform.timeseries_metrics
            WHERE device_id = $1
              AND metric_type = 'snmp'
              AND timestamp > now() - interval '24 hours'
            LIMIT 1
            """,
            [device_uid]
          )
        end)
      end,
      starrocks: fn ->
        case MetricConsumers.snmp_present?(device_uid) do
          {:ok, present} -> {:ok, present}
          {:error, _reason} -> :error
        end
      end
    )
  end

  defp cheap_snmp_present?(_device_uid), do: {:ok, false}

  defp interpret_exists(fun) when is_function(fun, 0) do
    case fun.() do
      {:ok, %{num_rows: n}} -> {:ok, n > 0}
      {:error, _reason} -> :error
    end
  rescue
    _ -> :error
  end

  # No `latest:true` and no `stats:count()` — those force DISTINCT ON over the
  # inventory plus ifIn/ifOut error laterals. A plain limit:1 is enough to
  # decide whether the Interfaces tab should exist.
  defp srql_inventory_present?(srql_module, device_uid, scope) do
    query = "in:interfaces device_id:\"#{escape_value(device_uid)}\" limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [_ | _]}} -> true
      _ -> false
    end
  end

  defp snmp_metrics_present?(srql_module, device_uid, scope) do
    query =
      "in:snmp_metrics device_id:\"#{escape_value(device_uid)}\" time:#{@snmp_presence_window} limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results}} when is_list(results) and results != [] -> true
      _ -> false
    end
  end

  defp cheap_or_srql_gnmi_present?(srql_module, device_uid, scope) do
    case cheap_gnmi_present?(device_uid) do
      {:ok, present} -> present
      :error -> gnmi_metrics_present?(srql_module, device_uid, scope)
    end
  end

  defp cheap_gnmi_present?(device_uid) when is_binary(device_uid) and device_uid != "" do
    MetricConsumers.fetch(
      cnpg: fn ->
        interpret_exists(fn ->
          Repo.query(
            """
            SELECT 1
            FROM platform.timeseries_metrics
            WHERE device_id = $1
              AND metric_type = 'gnmi'
              AND timestamp > now() - interval '24 hours'
            LIMIT 1
            """,
            [device_uid]
          )
        end)
      end,
      starrocks: fn -> :error end
    )
  end

  defp cheap_gnmi_present?(_device_uid), do: {:ok, false}

  defp gnmi_metrics_present?(srql_module, device_uid, scope) do
    query =
      "in:gnmi_metrics device_id:\"#{escape_value(device_uid)}\" time:#{@snmp_presence_window} limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results}} when is_list(results) and results != [] -> true
      _ -> false
    end
  rescue
    FunctionClauseError -> false
  end

  def load_gnmi_interface_summaries(srql_module, device_uid, scope, opts \\ []) do
    interface_filter =
      case Keyword.get(opts, :interface) do
        name when is_binary(name) ->
          if String.trim(name) == "", do: nil, else: name

        _ ->
          nil
      end

    limit = if interface_filter, do: @gnmi_single_interface_summary_limit, else: @gnmi_summary_limit

    query =
      [
        "in:gnmi_metrics",
        ~s(device_id:"#{escape_value(device_uid)}"),
        interface_filter && ~s(interface:"#{escape_value(interface_filter)}"),
        "time:#{@snmp_presence_window}",
        "sort:timestamp:desc",
        "limit:#{limit}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => rows}} when is_list(rows) ->
        rows
        |> Enum.filter(&is_map/1)
        |> Enum.reduce(%{}, fn row, acc ->
          iface_name = gnmi_row_interface(row)

          if is_binary(iface_name) and iface_name != "" do
            ts = row["timestamp"] || row["time"]
            metric = row["metric_name"]

            Map.update(
              acc,
              iface_name,
              %{
                name: iface_name,
                last_observed_at: ts,
                metrics: if(is_binary(metric), do: [metric], else: [])
              },
              fn existing ->
                %{
                  name: iface_name,
                  last_observed_at: existing.last_observed_at || ts,
                  metrics:
                    if(is_binary(metric) and metric not in existing.metrics,
                      do: [metric | existing.metrics],
                      else: existing.metrics
                    )
                }
              end
            )
          else
            acc
          end
        end)

      _ ->
        %{}
    end
  rescue
    FunctionClauseError -> %{}
  end

  defp gnmi_row_interface(row) when is_map(row) do
    tags_interface(Map.get(row, "tags")) || Map.get(row, "interface")
  end

  defp gnmi_row_interface(_), do: nil

  defp tags_interface(%{"interface" => iface}) when is_binary(iface) and iface != "", do: iface

  defp tags_interface(tags) when is_binary(tags) do
    case Jason.decode(tags) do
      {:ok, %{"interface" => iface}} when is_binary(iface) and iface != "" -> iface
      _ -> nil
    end
  end

  defp tags_interface(_), do: nil

  def merge_gnmi_interfaces(interfaces, srql_module, device_uid, scope) do
    gnmi_by_name = load_gnmi_interface_summaries(srql_module, device_uid, scope)
    merge_gnmi_interfaces(interfaces, gnmi_by_name, device_uid)
  end

  def merge_gnmi_interfaces(interfaces, gnmi_by_name, _device_uid) when map_size(gnmi_by_name) == 0 do
    interfaces
  end

  def merge_gnmi_interfaces(interfaces, gnmi_by_name, device_uid) do
    {updated, seen} =
      Enum.map_reduce(interfaces, MapSet.new(), fn iface, seen_acc ->
        key =
          Enum.find([Map.get(iface, "if_name"), Map.get(iface, "if_descr")], fn candidate ->
            is_binary(candidate) and Map.has_key?(gnmi_by_name, candidate)
          end)

        case key && Map.get(gnmi_by_name, key) do
          nil ->
            {iface, seen_acc}

          gnmi_info ->
            annotated =
              iface
              |> Map.put("gnmi_available", true)
              |> Map.put("telemetry_source", "gnmi")
              |> Map.put("gnmi_last_observed_at", gnmi_info.last_observed_at)
              |> Map.put("gnmi_metrics_available", Enum.reverse(gnmi_info.metrics))

            {annotated, MapSet.put(seen_acc, key)}
        end
      end)

    extra =
      gnmi_by_name
      |> Enum.reject(fn {name, _info} -> MapSet.member?(seen, name) end)
      |> Enum.sort_by(fn {name, _info} -> name end)
      |> Enum.map(fn {name, info} ->
        %{
          "device_id" => device_uid,
          "interface_uid" => "gnmi:#{name}",
          "if_index" => nil,
          "if_name" => name,
          "if_descr" => "gNMI #{name}",
          "telemetry_source" => "gnmi",
          "gnmi_available" => true,
          "gnmi_last_observed_at" => info.last_observed_at,
          "gnmi_metrics_available" => Enum.reverse(info.metrics),
          "inferred_from_gnmi" => true,
          "timestamp" => info.last_observed_at
        }
      end)

    updated ++ extra
  end

  @doc "Loads gNMI candidate metadata, override/profile context, suggestions, and assignments for `device_uid`."
  def load_gnmi_context(scope, device_uid, device_row \\ nil) do
    ServiceRadarWebNG.Gnmi.DeviceCollection.load_device_context(scope, device_uid, device_row)
  end

  defp load_snmp_derived_interfaces(srql_module, device_uid, scope) do
    query =
      Enum.join(
        [
          "in:snmp_metrics",
          ~s(device_id:"#{escape_value(device_uid)}"),
          "time:#{@snmp_presence_window}",
          "bucket:24h",
          "agg:count",
          "series:if_index",
          "limit:#{@interfaces_limit}"
        ],
        " "
      )

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => rows}} when is_list(rows) ->
        rows
        |> Enum.filter(&is_map/1)
        |> Enum.map(&snmp_series_if_index/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.map(&snmp_derived_interface(device_uid, &1))

      _ ->
        []
    end
  end

  defp snmp_series_if_index(row) when is_map(row) do
    parse_if_index(Map.get(row, "series") || Map.get(row, "if_index"))
  end

  defp snmp_series_if_index(_row), do: nil

  defp parse_if_index(value) when is_integer(value) and value >= 0, do: value

  defp parse_if_index(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        nil

      match = Regex.run(~r/(\d+)\s*$/, trimmed) ->
        match |> List.last() |> String.to_integer()

      true ->
        nil
    end
  end

  defp parse_if_index(_value), do: nil

  defp snmp_derived_interface(device_uid, if_index) do
    %{
      "device_id" => device_uid,
      "interface_uid" => "ifindex:#{if_index}",
      "if_index" => if_index,
      "if_name" => "if#{if_index}",
      "if_descr" => "SNMP ifIndex #{if_index}",
      "inferred_from_metrics" => true
    }
  end

  defp favorited_interface?(favorited_uids, uid, if_index) when is_integer(if_index) do
    canonical = "ifindex:#{if_index}"

    (is_binary(uid) and MapSet.member?(favorited_uids, uid)) or
      MapSet.member?(favorited_uids, canonical)
  end

  defp escape_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  defp escape_value(other), do: escape_value(to_string(other))

  defp format_error(%Jason.DecodeError{} = err), do: Exception.message(err)
  defp format_error(%ArgumentError{} = err), do: Exception.message(err)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
