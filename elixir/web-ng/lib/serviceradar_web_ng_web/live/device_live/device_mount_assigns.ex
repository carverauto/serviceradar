defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceMountAssigns do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [stream: 3, stream_configure: 3]

  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityData
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.MtrRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareRuntime

  def assign_defaults(socket, opts) when is_list(opts) do
    socket
    |> assign(:page_title, "Device")
    |> assign(:devices_return_path, "/devices")
    |> assign(:device_uid, nil)
    |> assign(:device_details_request_ref, nil)
    |> assign(:details_loading, false)
    |> assign(:device_load_mode, :full)
    |> assign(:device_refresh_last_at, nil)
    |> assign(:device_refresh_timer, nil)
    |> assign(:results, [])
    |> assign(:source_retirement, nil)
    |> assign(:source_observations, [])
    |> assign(:deletion_sightings, nil)
    |> assign(:panels, [])
    |> assign(:metric_sections, [])
    |> assign(:sysmon_presence, false)
    |> assign(:sysmon_profile_info, nil)
    |> assign(:snmp_polling_source, ServiceRadarWebNGWeb.DeviceLive.SNMPPollingSource.empty())
    |> assign(:available_profiles, [])
    |> assign(:availability, nil)
    |> assign(:availability_request_ref, nil)
    |> assign(:availability_reload_pending, false)
    |> assign(:availability_request_source, nil)
    |> assign(:agent_availability, [])
    |> assign(:merged_availability, nil)
    |> assign(:composite_verdicts, [])
    |> assign(:healthcheck_summary, nil)
    |> assign(:bumblebee_postures, [])
    |> assign(:bumblebee_findings, [])
    |> assign(:bumblebee_error, nil)
    |> assign(:has_bumblebee_exposure, false)
    |> assign(:virtualization_summary, nil)
    |> assign(:has_virtualization_guests, false)
    |> assign(:rdp_desktop_target, nil)
    |> assign(:sweep_results, nil)
    |> assign(:process_metrics, nil)
    |> assign(:process_metrics_search, "")
    |> assign(:process_metrics_page, 1)
    |> assign(:process_listeners_search, "")
    |> assign(:process_listeners_page, 1)
    |> assign(:can_view_anomaly_capacity, false)
    |> assign(:anomaly_capacity, AnomalyCapacityData.empty())
    |> assign(:anomaly_capacity_page, 1)
    |> assign(:anomaly_capacity_filters, %{"severity" => "all", "status" => "all", "sort" => "newest"})
    |> assign(:selected_anomaly_capacity_detail, nil)
    |> assign(:anomaly_capacity_detail, nil)
    |> assign(:anomaly_capacity_detail_metric_sections, [])
    |> assign(:limit, Keyword.fetch!(opts, :default_limit))
    |> assign(:flows_limit, Keyword.fetch!(opts, :flows_limit))
    |> assign(:srql, default_srql())
    |> assign(:editing, false)
    |> assign(:device_form, to_form(%{}, as: :device))
    |> assign(:device_snmp_credential, nil)
    |> assign(:snmp_credential_form, to_form(%{}, as: :snmp))
    |> assign(:network_interfaces, [])
    |> assign(:interfaces_error, nil)
    |> assign(:has_ifaces, false)
    |> assign(:interfaces_count, nil)
    |> assign(:interface_availability, :checking)
    |> assign(:interfaces_loading, false)
    |> assign(:interfaces_request_ref, nil)
    |> assign(:discovery_job, nil)
    |> assign(:selected_interfaces, MapSet.new())
    |> assign(:favorited_interfaces, MapSet.new())
    |> assign(:northbound_interface_actions, [])
    |> assign(:northbound_interface_actions_loading, false)
    |> assign(:northbound_interface_actions_loaded, false)
    |> assign(:show_northbound_interface_action_modal, false)
    |> assign(:northbound_interface_action_form, to_form(%{}, as: :action))
    |> assign(:northbound_interface_action_error, nil)
    |> assign(:northbound_interface_launch_action, nil)
    |> assign(:northbound_device_history, [])
    |> assign(:northbound_device_history_error, nil)
    |> assign(:northbound_launch_notice, nil)
    |> assign(:show_interfaces_bulk_edit, false)
    |> assign(:interfaces_bulk_edit_sources, %{})
    |> assign(:interfaces_bulk_edit_form, to_form(%{"action" => "favorite"}, as: :bulk))
    |> assign(:interface_metrics, nil)
    |> assign(:interface_metrics_loading, false)
    |> assign(:interface_metrics_request_ref, nil)
    |> assign(:interface_metrics_time_range, nil)
    |> assign(:gnmi_metrics_refresh_timer, nil)
    |> assign(:metrics_enabled_interfaces, MapSet.new())
    |> assign(:interface_metrics_busy, false)
    |> assign(:interface_metrics_pending, %{})
    |> assign(:interface_metrics_flush_token, nil)
    |> assign(:interface_metrics_flush_timer, nil)
    |> assign(:gnmi_context, nil)
    |> assign(:gnmi_editor_open, false)
    |> assign(:gnmi_override_form, nil)
    |> assign(:gnmi_credentials, [])
    |> assign(:gnmi_rules, [])
    |> assign(:gnmi_known_pools, ["pool-core-01"])
    |> assign(:gnmi_probe_loading, false)
    |> assign(:gnmi_probe_result, nil)
    |> assign(:gnmi_probe_error, nil)
    |> assign(:gnmi_probe_request_ref, nil)
    |> assign(:device_flows, [])
    |> assign(:flows_error, nil)
    |> assign(:rdns_map, %{})
    |> assign(:geo_iso2_map, %{})
    |> assign(:flows_pagination, %{})
    |> assign(:has_flows, false)
    |> assign(:flow_availability, :checking)
    |> assign(:flows_loading, false)
    |> assign(:flows_request_ref, nil)
    |> assign(:pagination_page, 1)
    |> assign(:device_logs, [])
    |> assign(:logs_error, nil)
    |> assign(:logs_pagination, %{})
    |> assign(:logs_loading, false)
    |> assign(:logs_request_ref, nil)
    |> assign(:logs_cursor, nil)
    |> assign(:has_logs, false)
    |> assign(:logs_limit, Keyword.fetch!(opts, :logs_limit))
    |> assign(:device_snmp_traps, [])
    |> assign(:snmp_traps_error, nil)
    |> assign(:snmp_traps_pagination, %{})
    |> assign(:snmp_traps_loading, false)
    |> assign(:snmp_traps_request_ref, nil)
    |> assign(:snmp_traps_cursor, nil)
    |> assign(:has_snmp_traps, false)
    |> assign(:flow_stats, %{})
    |> assign(:flow_stats_loading, true)
    |> assign(:flow_sparkline_json, "[]")
    |> assign(:flow_proto_json, "[]")
    |> assign(:flow_chart_keys_json, "[]")
    |> assign(:flow_chart_points_json, "[]")
    |> assign(:flow_top_talkers_json, "[]")
    |> assign(:flow_top_destinations_json, "[]")
    |> assign(:flow_top_peers_json, "[]")
    |> assign(:flow_top_ports_json, "[]")
    |> assign(:flow_top_protocols_json, "[]")
    |> assign(:flow_facets, %{protocols: [], directions: [], services: []})
    |> assign(:flow_stats_request_ref, nil)
    |> assign(:flow_ip_request_ref, nil)
    |> assign(:device_metrics_request_ref, nil)
    |> assign(:metrics_loading, false)
    |> assign(:sysmon_time_range, "last_24h")
    |> assign(:sysmon_identity, nil)
    |> assign(:flow_active_facets, %{})
    |> assign(:flow_active_topn, nil)
    |> assign(:flow_zoom_range, nil)
    |> assign(:ip_aliases, [])
    |> assign(:ip_alias_error, nil)
    |> assign(:show_stale_aliases, false)
    |> assign(:mtr_traces, [])
    |> assign(:mtr_recent_traces, [])
    |> assign(:mtr_pending_jobs, [])
    |> assign(:mtr_trends, %{hops: [], latency: []})
    |> assign(:mtr_page, 1)
    |> assign(:mtr_page_size, MtrRuntime.default_page_size())
    |> assign(:mtr_total_count, 0)
    |> assign(:mtr_coverage, %{trace_count: 0, earliest_time: nil, latest_time: nil})
    |> assign(:mtr_retention_status, %{configured_days: 30, status: :degraded, tables: %{}})
    |> assign(:has_mtr, false)
    |> assign(:hardware_health_summary, nil)
    |> assign(:availability_heatmap, nil)
    |> assign(:hardware_sensors, [])
    |> assign(:hardware_entities, [])
    |> assign(:hardware_resources, [])
    |> assign(:has_hardware_health, false)
    |> assign(:has_hardware_inventory, false)
    |> assign(:show_mtr_trace_modal, false)
    |> assign(:selected_mtr_trace, nil)
    |> assign(:selected_mtr_hops, [])
    |> assign(:camera_sources, [])
    |> assign(:camera_inventory_error, nil)
    |> assign(:active_camera_relay_session, nil)
    |> assign(:last_camera_relay_session, nil)
    |> assign(:camera_access_recheck_armed?, false)
    |> assign(:active_tab, "details")
    |> assign(:device_events, [])
    |> assign(:device_events_query, nil)
    |> assign(:events_loading, false)
    |> assign(:events_error, nil)
    |> assign(:events_request_ref, nil)
    |> assign(:device_alerts, [])
    |> assign(:alerts_loading, false)
    |> assign(:alerts_error, nil)
    |> assign(:alerts_request_ref, nil)
    |> assign(:lag_members_by_interface, %{})
    |> assign(:l2_subtab, "vlans")
    |> assign(:l2_pages, %{"vlans" => 1, "stp" => 1, "arp" => 1, "fdb" => 1, "neighbours" => 1})
    |> assign(:l2_has_next, %{
      "vlans" => false,
      "stp" => false,
      "arp" => false,
      "fdb" => false,
      "neighbours" => false
    })
    |> assign(:l2_row_counts, %{
      "vlans" => 0,
      "stp" => 0,
      "arp" => 0,
      "fdb" => 0,
      "neighbours" => 0
    })
    |> assign(:l2_errors, %{})
    |> assign(:routing_pages, %{"bgp" => 1, "igp" => 1, "bfd" => 1, "l2vpn" => 1})
    |> assign(:routing_has_next, %{
      "bgp" => false,
      "igp" => false,
      "bfd" => false,
      "l2vpn" => false
    })
    |> assign(:routing_row_counts, %{"bgp" => 0, "igp" => 0, "bfd" => 0, "l2vpn" => 0})
    |> assign(:routing_errors, %{})
    |> configure_routing_l2_streams()
    |> SoftwareRuntime.assign_defaults()
    |> DeviceLocationRuntime.assign_defaults()
  end

  defp configure_routing_l2_streams(socket) do
    socket
    |> stream_configure(:device_l2_vlans, dom_id: &stream_row_dom_id("device-l2-vlan", &1, [:id, :vlan_id]))
    |> stream_configure(
      :device_l2_stp_ports,
      dom_id: &stream_row_dom_id("device-l2-stp", &1, [:id, :instance_id, :if_name])
    )
    |> stream_configure(
      :device_l2_arp_entries,
      dom_id: &stream_row_dom_id("device-l2-arp", &1, [:id, :vrf, :ip_address])
    )
    |> stream_configure(
      :device_l2_fdb_entries,
      dom_id: &stream_row_dom_id("device-l2-fdb", &1, [:id, :vlan_id, :mac_address, :if_name])
    )
    |> stream_configure(
      :device_l2_neighbours,
      dom_id:
        &stream_row_dom_id("device-l2-neighbour", &1, [
          :id,
          :protocol,
          :local_if_name,
          :neighbor_id,
          :neighbor_port,
          :neighbor_ip
        ])
    )
    |> stream_configure(
      :device_routing_bgp,
      dom_id: &stream_row_dom_id("device-routing-bgp", &1, [:id, :vrf, :peer_ip])
    )
    |> stream_configure(
      :device_routing_igp,
      dom_id:
        &stream_row_dom_id("device-routing-igp", &1, [
          :id,
          :protocol,
          :level_or_area,
          :interface_name,
          :neighbor_id
        ])
    )
    |> stream_configure(
      :device_routing_bfd,
      dom_id:
        &stream_row_dom_id("device-routing-bfd", &1, [
          :id,
          :vrf,
          :remote_ip,
          :interface_name
        ])
    )
    |> stream_configure(
      :device_routing_l2vpn,
      dom_id: &stream_row_dom_id("device-routing-l2vpn", &1, [:id, :service_type, :service_name])
    )
    |> stream(:device_l2_vlans, [])
    |> stream(:device_l2_stp_ports, [])
    |> stream(:device_l2_arp_entries, [])
    |> stream(:device_l2_fdb_entries, [])
    |> stream(:device_l2_neighbours, [])
    |> stream(:device_routing_bgp, [])
    |> stream(:device_routing_igp, [])
    |> stream(:device_routing_bfd, [])
    |> stream(:device_routing_l2vpn, [])
  end

  defp stream_row_dom_id(prefix, row, keys) do
    case Map.get(row, :id) do
      id when is_binary(id) and id != "" ->
        "#{prefix}-#{sanitize_dom_token(id)}"

      _ ->
        suffix =
          keys
          |> Enum.map_join("-", fn key -> row |> Map.get(key) |> to_string() |> sanitize_dom_token() end)
          |> String.trim("-")

        if suffix == "", do: "#{prefix}-#{:erlang.phash2(row)}", else: "#{prefix}-#{suffix}"
    end
  end

  defp sanitize_dom_token(value) do
    String.replace(value, ~r/[^a-zA-Z0-9_-]/, "-")
  end

  defp default_srql do
    %{
      enabled: true,
      entity: "devices",
      page_path: nil,
      query: nil,
      draft: nil,
      error: nil,
      viz: nil,
      loading: false,
      builder_available: false,
      builder_open: false,
      builder_supported: false,
      builder_sync: false,
      builder: %{}
    }
  end
end
