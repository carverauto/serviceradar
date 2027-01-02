defmodule ServiceRadarWebNGWeb.DeviceLive.ShowTemplate do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.AgentComponents
  import ServiceRadarWebNGWeb.DeviceLive.AllMetadataComponents
  import ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponents
  import ServiceRadarWebNGWeb.DeviceLive.AnsiblePanelComponents
  import ServiceRadarWebNGWeb.DeviceLive.AvailabilityComponents
  import ServiceRadarWebNGWeb.DeviceLive.BumblebeeComponents
  import ServiceRadarWebNGWeb.DeviceLive.CameraComponents
  import ServiceRadarWebNGWeb.DeviceLive.CompositeVerdictComponents
  import ServiceRadarWebNGWeb.DeviceLive.DeviceEditComponents
  import ServiceRadarWebNGWeb.DeviceLive.DeviceHeaderComponents
  import ServiceRadarWebNGWeb.DeviceLive.DeviceLocationComponents
  import ServiceRadarWebNGWeb.DeviceLive.DevicePropertiesComponents
  import ServiceRadarWebNGWeb.DeviceLive.DeviceSummaryComponents
  import ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents
  import ServiceRadarWebNGWeb.DeviceLive.DiscoverySourcesComponents
  import ServiceRadarWebNGWeb.DeviceLive.FactProvenanceComponents
  import ServiceRadarWebNGWeb.DeviceLive.FlowComponents
  import ServiceRadarWebNGWeb.DeviceLive.HardwareHealthComponents
  import ServiceRadarWebNGWeb.DeviceLive.HealthcheckComponents
  import ServiceRadarWebNGWeb.DeviceLive.InterfaceComponents
  import ServiceRadarWebNGWeb.DeviceLive.LogComponents
  import ServiceRadarWebNGWeb.DeviceLive.MetricSectionComponents
  import ServiceRadarWebNGWeb.DeviceLive.MtrComponents
  import ServiceRadarWebNGWeb.DeviceLive.OcsfComponents
  import ServiceRadarWebNGWeb.DeviceLive.ProcessMetricsComponents
  import ServiceRadarWebNGWeb.DeviceLive.SnmpTrapComponents
  import ServiceRadarWebNGWeb.DeviceLive.SoftwareComponents
  import ServiceRadarWebNGWeb.DeviceLive.SweepComponents
  import ServiceRadarWebNGWeb.DeviceLive.SysmonProfileComponents
  import ServiceRadarWebNGWeb.DeviceLive.VirtualizationComponents
  import ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents

  import ServiceRadarWebNGWeb.NorthboundActionComponents,
    only: [northbound_action_history: 1, northbound_action_modal: 1]

  alias ServiceRadarWebNG.Devices.SNMPReadings
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Table, as: TablePlugin
  alias ServiceRadarWebNGWeb.DeviceLive.AlertsData
  alias ServiceRadarWebNGWeb.DeviceLive.DeletionSightingsComponents
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceEditAccess
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceStateData
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.EventsData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.MetadataData
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData
  alias ServiceRadarWebNGWeb.DeviceLive.RemoteAccessData
  alias ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components
  alias ServiceRadarWebNGWeb.DeviceLive.SnmpTrapData
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.SourceRetiredData
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Listeners
  alias ServiceRadarWebNGWeb.ObservabilityPaths

  def render(assigns) do
    # The metadata summary renders links, so it takes the socket's enriched row,
    # which is absent until the device has loaded. Every other section takes the
    # row as stored.
    metadata_row = Map.get(assigns, :device_row)
    device_row = List.first(Enum.filter(assigns.results, &is_map/1))
    rdp_desktop_target = Map.get(assigns, :rdp_desktop_target)

    edit_access = Map.get(assigns, :edit_access) || DeviceEditAccess.fleet_wide(assigns.current_scope)

    assigns =
      assigns
      |> assign(:metadata_row, metadata_row)
      |> assign(:device_row, device_row)
      |> assign(:rdp_desktop_target, rdp_desktop_target)
      |> assign(:can_edit, edit_access.can_edit)
      |> assign(
        :can_edit_location,
        RBAC.can?(assigns.current_scope, "devices.update") and
          is_map(device_row) and
          Map.get(device_row, "uid") == assigns.device_uid
      )
      |> assign(:edit_disabled_reason, if(edit_access.show_disabled, do: edit_access.reason))
      |> assign(:can_manage, can_manage_device?(assigns.current_scope))
      |> assign(:can_console, can_console_device?(assigns.current_scope))
      |> assign(:can_remote_access, RemoteAccessData.can_ssh?(assigns.current_scope, device_row))
      |> assign(:can_remote_access_app, RemoteAccessData.can_app?(assigns.current_scope))
      |> assign(
        :can_manage_rdp_targets,
        RemoteAccessData.can_manage_rdp_targets?(assigns.current_scope, device_row)
      )
      |> assign(:can_run_ansible, can_run_ansible?(assigns.current_scope))
      |> assign(
        :can_view_northbound_history,
        RBAC.can?(assigns.current_scope, "northbound.actions.view")
      )
      |> assign(:device_ansible_managed, DeviceStateData.ansible_managed?(device_row))
      |> assign(:device_deleted, DeviceStateData.deleted?(device_row))
      |> assign(:device_source_retired, SourceRetiredData.marked?(device_row))
      |> assign(
        :device_active,
        device_active_state(device_row, MetadataData.row_metadata(device_row))
      )
      |> assign(:device_display_name, DeviceStateData.display_name(device_row))
      |> assign(:agent_device, DeviceStateData.agent?(device_row))
      |> assign(
        :proxmox_console_target,
        DeviceStateData.proxmox_console_target?(Map.get(assigns, :virtualization_summary))
      )
      |> assign(
        :proxmox_console_path,
        DeviceStateData.proxmox_console_path(
          assigns.device_uid,
          Map.get(assigns, :virtualization_summary)
        )
      )
      |> assign(
        :proxmox_console_action_label,
        DeviceStateData.proxmox_console_action_label(Map.get(assigns, :virtualization_summary))
      )
      |> assign(
        :rdp_enable_path,
        RemoteAccessData.rdp_target_new_path(assigns.device_uid, device_row)
      )
      |> assign(
        :rdp_launch_path,
        if(is_map(rdp_desktop_target),
          do: RemoteAccessData.rdp_launch_path(assigns.device_uid)
        )
      )
      |> assign(
        :active_fingerprint_tab_visible,
        active_fingerprint_tab_visible?(device_row, assigns.current_scope)
      )
      |> assign(:process_listeners_tab_visible, process_listeners_tab_visible?(device_row))
      |> assign(:software_tab_visible, software_tab_visible?(device_row, assigns))
      |> assign(:sysmon_metrics_visible, sysmon_metrics_visible?(assigns))
      |> assign(
        :metric_sections_to_render,
        if sysmon_metrics_visible?(assigns) do
          Enum.filter(assigns.metric_sections, fn section ->
            is_binary(Map.get(section, :error)) or
              Map.get(section, :panels, []) != [] or Map.get(section, :rows, []) != [] or
              not is_nil(Map.get(section, :header_value)) or
              not is_nil(Map.get(section, :header_stats))
          end)
        else
          []
        end
      )

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="mx-auto max-w-7xl p-6">
        <.device_show_header
          active_tab={@active_tab}
          device_uid={@device_uid}
          device_display_name={@device_display_name}
          agent_device={@agent_device}
          device_deleted={@device_deleted}
          device_source_retired={@device_source_retired}
          device_active={@device_active}
          device_ansible_managed={@device_ansible_managed}
          can_run_ansible={@can_run_ansible}
          can_console={@can_console}
          can_remote_access={@can_remote_access}
          can_view_ncm={ServiceRadarWebNG.RBAC.can?(@current_scope, "ncm.configs.view")}
          can_remote_access_app={@can_remote_access_app}
          can_manage_rdp_targets={@can_manage_rdp_targets}
          can_edit={@can_edit}
          edit_disabled_reason={@edit_disabled_reason}
          can_manage={@can_manage}
          editing={@editing}
          proxmox_console_target={@proxmox_console_target}
          proxmox_console_path={@proxmox_console_path}
          proxmox_console_action_label={@proxmox_console_action_label}
          rdp_launch_path={@rdp_launch_path}
          rdp_enable_path={@rdp_enable_path}
          devices_return_path={@devices_return_path}
        />

        <div class="grid grid-cols-1 gap-4">
          <div :if={is_nil(@device_row)} class="text-sm text-sr-muted p-4">
            No device row returned for this query.
          </div>

          <.device_summary_section
            :if={is_map(@device_row) and not @editing}
            device_row={@device_row}
            device_deleted={@device_deleted}
            source_retirement={@source_retirement}
            editing={@editing}
            can_edit_location={@can_edit_location}
            snmp_polling_source={@snmp_polling_source}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />

          <.device_location_modal
            open={@location_modal_open}
            form={@location_form}
            error={@location_error}
            mapbox={@location_mapbox}
            device_display_name={@device_display_name}
            address_query={@location_address_query}
            address_suggestions={@location_address_suggestions}
            address_searching={@location_address_searching}
            address_searched={@location_address_searched}
            address_error={@location_address_error}
            has_location={
              not is_nil(ServiceRadar.Inventory.DeviceLocation.extract(@device_row).location)
            }
          />

          <.device_edit_section
            :if={is_map(@device_row) and @editing}
            device_row={@device_row}
            device_form={@device_form}
            device_snmp_credential={@device_snmp_credential}
            snmp_credential_form={@snmp_credential_form}
            can_save_snmp={@current_scope.user.role in [:operator, :admin]}
            can_clear_snmp={@current_scope.user.role == :admin}
          />

          <div class={[
            "grid grid-cols-1 gap-4",
            is_map(@device_row) &&
              "lg:grid-cols-[13.5rem_minmax(0,1fr)] lg:items-start lg:gap-6"
          ]}>
            <.device_tabs
              :if={is_map(@device_row)}
              device_row={@device_row}
              active_tab={@active_tab}
              software_tab_visible={@software_tab_visible}
              snmp_visible={SNMPReadings.authorize(@current_scope) == :ok}
              has_virtualization_guests={@has_virtualization_guests}
              has_ifaces={@has_ifaces}
              has_flows={@has_flows}
              details_loading={@details_loading}
              interface_availability={@interface_availability}
              flow_availability={@flow_availability}
              has_logs={@has_logs}
              has_snmp_traps={@has_snmp_traps}
              sysmon_presence={@sysmon_presence}
              active_fingerprint_tab_visible={@active_fingerprint_tab_visible}
              process_listeners_tab_visible={@process_listeners_tab_visible}
              has_mtr={@has_mtr}
              has_hardware_health={@has_hardware_health}
              has_hardware_inventory={@has_hardware_inventory}
              power_tab_visible={RBAC.can?(@current_scope, "accounting.view")}
              can_view_l2={RBAC.can?(@current_scope, "devices.view")}
              can_view_routing={RBAC.can?(@current_scope, "observability.events.view")}
              configs_tab_visible={RBAC.can?(@current_scope, "ncm.configs.view")}
              interfaces_count={
                interfaces_badge_count(@network_interfaces, Map.get(assigns, :interfaces_count))
              }
              guests_count={guests_badge_count(@virtualization_summary)}
              process_listeners_count={process_listeners_badge_count(@device_row)}
              events_count={events_badge_count(@device_events)}
              open_alerts_count={alerts_badge_count(@hardware_health_summary, @device_alerts)}
              logs_count={logs_badge_count(@device_logs, @logs_pagination)}
            />

            <div class="min-w-0">
              <div :if={@active_tab == "details"}>
                <div class="grid grid-cols-1 gap-4">
                  <.overview_summary_strip
                    :if={is_map(@hardware_health_summary)}
                    device_uid={@device_uid}
                    uptime_seconds={@hardware_health_summary[:uptime_seconds]}
                    last_reboot_at={@hardware_health_summary[:last_reboot_at]}
                    cve_summary={@hardware_health_summary[:cve_summary]}
                    open_alerts_count={@hardware_health_summary[:open_alerts_count]}
                  />
                  <.availability_heatmap_card
                    :if={is_map(@availability_heatmap)}
                    heatmap={@availability_heatmap}
                  />
                  <.per_core_cpu_grid
                    :if={
                      is_map(@hardware_health_summary) and
                        is_list(@hardware_health_summary[:cpu_trends]) and
                        @hardware_health_summary[:cpu_trends] != []
                    }
                    cores={@hardware_health_summary[:cpu_trends]}
                  />
                  <.per_module_memory_grid
                    :if={
                      is_map(@hardware_health_summary) and
                        is_list(@hardware_health_summary[:memory_trends]) and
                        @hardware_health_summary[:memory_trends] != []
                    }
                    modules={@hardware_health_summary[:memory_trends]}
                  />
                  <.stacked_memory_bar
                    :if={
                      is_map(@hardware_health_summary) and
                        is_map(@hardware_health_summary[:memory_breakdown])
                    }
                    used_pct={@hardware_health_summary[:memory_breakdown][:used_pct] || 0}
                    buffers_pct={@hardware_health_summary[:memory_breakdown][:buffers_pct] || 0}
                    cached_pct={@hardware_health_summary[:memory_breakdown][:cached_pct] || 0}
                    free_pct={@hardware_health_summary[:memory_breakdown][:free_pct] || 0}
                    swap_pct={@hardware_health_summary[:memory_breakdown][:swap_pct] || 0}
                  />
                  <.ocsf_info_section
                    :if={is_map(@device_row)}
                    device_row={@device_row}
                    vulnerability_score={@software.risk_score}
                  />

                  <DeletionSightingsComponents.section
                    sightings={@deletion_sightings}
                    current_scope={@current_scope}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.discovery_sources_section
                    :if={is_map(@device_row)}
                    device_row={@device_row}
                    source_observations={@source_observations}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.metadata_summary_section
                    :if={is_map(@metadata_row)}
                    device_row={@metadata_row}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.fact_provenance_section
                    :if={is_map(@device_row)}
                    device_row={@device_row}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.all_metadata_section :if={is_map(@device_row)} device_row={@device_row} />

                  <.network_visibility_section
                    :if={is_map(@device_row)}
                    device_row={@device_row}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.agents_section :if={is_map(@device_row)} device_row={@device_row} />

                  <.ansible_operations_section
                    :if={is_map(@device_row) and @device_awx_managed}
                    device_uid={@device_uid}
                    device_awx_managed={@device_awx_managed}
                    can_view_ansible_operations={@can_view_ansible_operations}
                    can_run_ansible={@can_run_ansible}
                    device_deleted={@device_deleted}
                    ansible_controller_id={@ansible_controller_id}
                    operation_history={@ansible_operation_history}
                    playbooks={@ansible_playbooks}
                    launch_open={@ansible_launch_open}
                    selected_playbook_id={@ansible_selected_playbook_id}
                    vars={@ansible_vars}
                    var_values={@ansible_var_values}
                    launch_notice={@ansible_launch_notice}
                    launch_ready={@ansible_launch_ready}
                    launch_resolution={@ansible_launch_resolution}
                    launch_readiness={@ansible_launch_readiness}
                    launch_form={@ansible_launch_form}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.camera_streams_section
                    :if={
                      camera_streams_visible?(
                        @camera_sources,
                        @camera_inventory_error,
                        @active_camera_relay_session,
                        @last_camera_relay_session
                      )
                    }
                    camera_sources={@camera_sources}
                    inventory_error={@camera_inventory_error}
                    active_session={@active_camera_relay_session}
                    last_session={@last_camera_relay_session}
                  />

                  <.merged_availability_section
                    :if={is_map(@merged_availability)}
                    availability={@merged_availability}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.availability_section :if={is_map(@availability)} availability={@availability} />

                  <.agent_availability_section
                    :if={is_list(@agent_availability)}
                    rows={@agent_availability}
                    merged_availability={@merged_availability}
                    device_row={@device_row}
                    sweep_results={@sweep_results}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.composite_verdict_section entries={@composite_verdicts} />

                  <.healthcheck_section
                    :if={is_map(@healthcheck_summary)}
                    summary={@healthcheck_summary}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.bumblebee_section
                    :if={@has_bumblebee_exposure or is_binary(@bumblebee_error)}
                    postures={@bumblebee_postures}
                    findings={@bumblebee_findings}
                    error={@bumblebee_error}
                    has_exposure={@has_bumblebee_exposure}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.virtualization_section
                    :if={is_map(@virtualization_summary)}
                    summary={@virtualization_summary}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.sweep_status_section
                    :if={is_map(@sweep_results)}
                    sweep_results={@sweep_results}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.ip_aliases_section
                    :if={is_list(@ip_aliases)}
                    aliases={@ip_aliases}
                    show_stale={@show_stale_aliases}
                    error={@ip_alias_error}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.northbound_action_history
                    :if={@can_view_northbound_history}
                    title="Action History"
                    subtitle="Recent actions for this device and its interfaces"
                    entries={@northbound_device_history}
                    error={@northbound_device_history_error}
                    notice={@northbound_launch_notice}
                    empty_message="No action invocations have been recorded for this device yet."
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.metric_sections_content
                    sections={@metric_sections_to_render}
                    device_uid={@device_uid}
                    time_range={@sysmon_time_range}
                    metrics_loading={@metrics_loading}
                    timezone={@current_scope.user.timezone}
                  />

                  <.process_metrics_section
                    :if={@sysmon_metrics_visible and is_list(@process_metrics)}
                    metrics={@process_metrics}
                    search={@process_metrics_search}
                    page={@process_metrics_page}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                  />

                  <.anomaly_capacity_section
                    :if={@can_view_anomaly_capacity}
                    loading={@metrics_loading}
                    load_mode={@device_load_mode}
                    overview={@anomaly_capacity}
                    anomaly_page={@anomaly_capacity_page}
                    anomaly_filters={@anomaly_capacity_filters}
                    detail={@anomaly_capacity_detail}
                    device_uid={@device_uid}
                    device_display_name={@device_display_name}
                    metric_sections={@anomaly_capacity_detail_metric_sections}
                    timezone={@current_scope.user.timezone}
                  />

                  <%= for panel <- @panels do %>
                    <%= if panel.plugin == TablePlugin and length(@results) == 1 and is_map(@device_row) do %>
                      <.device_properties_card row={@device_row} />
                    <% else %>
                      <.live_component
                        module={panel.plugin}
                        id={"device-#{panel.id}"}
                        title={panel.title}
                        panel_assigns={
                          Map.put(panel.assigns, :timezone, @current_scope.user.timezone)
                        }
                      />
                    <% end %>
                  <% end %>
                </div>
              </div>

              <div :if={@active_tab == "software" and @software_tab_visible}>
                <.software_tab
                  software={@software}
                  view={@software_view}
                  commands={@software_commands}
                  loading={@software_loading}
                  agent?={device_has_agent?(@device_row)}
                  permissions={SoftwareRuntime.permissions(@current_scope)}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                />
              </div>

              <div :if={@active_tab == "guests" and @has_virtualization_guests}>
                <.virtualization_guests_tab
                  summary={@virtualization_summary}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                />
              </div>

              <.live_component
                :if={@active_tab == "snmp" and is_map(@device_row)}
                module={ServiceRadarWebNGWeb.DeviceLive.SNMPPanel}
                id={"device-snmp-#{@device_uid}"}
                device_uid={@device_uid}
                current_scope={@current_scope}
              />

              <div :if={@active_tab == "interfaces" and (@has_ifaces or @details_loading)}>
                <.interfaces_tab_content
                  interfaces={@network_interfaces}
                  error={@interfaces_error}
                  selected_interfaces={@selected_interfaces}
                  favorited_interfaces={@favorited_interfaces}
                  device_uid={@device_uid}
                  timezone={@current_scope.user.timezone}
                  interface_metrics={@interface_metrics}
                  interface_metrics_time_range={@interface_metrics_time_range}
                  loading={
                    DeviceTabRuntime.tab_content_loading?(
                      @interfaces_loading,
                      @details_loading,
                      @network_interfaces
                    )
                  }
                  metrics_loading={@interface_metrics_loading}
                  discovery_job={@discovery_job}
                  northbound_actions={@northbound_interface_actions}
                  northbound_actions_loading={@northbound_interface_actions_loading}
                  can_launch_northbound={can_launch_northbound_actions?(@current_scope)}
                  can_edit={@can_manage}
                  can_probe_gnmi={can_probe_gnmi?(@current_scope)}
                  can_manage_gnmi={can_manage_gnmi?(@current_scope)}
                  gnmi_context={@gnmi_context}
                  gnmi_editor_open={Map.get(assigns, :gnmi_editor_open, false)}
                  gnmi_override_form={Map.get(assigns, :gnmi_override_form)}
                  gnmi_credentials={Map.get(assigns, :gnmi_credentials, [])}
                  gnmi_rules={Map.get(assigns, :gnmi_rules, [])}
                  gnmi_known_pools={Map.get(assigns, :gnmi_known_pools, ["pool-core-01"])}
                  gnmi_probe_loading={@gnmi_probe_loading}
                  gnmi_probe_result={@gnmi_probe_result}
                  gnmi_probe_error={@gnmi_probe_error}
                  snmp_polling_source={@snmp_polling_source}
                  interface_metrics_busy={@interface_metrics_busy}
                  lag_members_by_interface={Map.get(assigns, :lag_members_by_interface, %{})}
                />
              </div>

              <div :if={@active_tab == "l2" and RBAC.can?(@current_scope, "devices.view")}>
                <RoutingL2Components.l2_switching_panel
                  subtab={Map.get(assigns, :l2_subtab, "vlans")}
                  vlans={@streams.device_l2_vlans}
                  stp_ports={@streams.device_l2_stp_ports}
                  arp_entries={@streams.device_l2_arp_entries}
                  fdb_entries={@streams.device_l2_fdb_entries}
                  neighbours={@streams.device_l2_neighbours}
                  pages={Map.get(assigns, :l2_pages, %{})}
                  has_next={Map.get(assigns, :l2_has_next, %{})}
                  row_counts={Map.get(assigns, :l2_row_counts, %{})}
                  errors={Map.get(assigns, :l2_errors, %{})}
                />
              </div>

              <div :if={
                @active_tab == "routing" and RBAC.can?(@current_scope, "observability.events.view")
              }>
                <RoutingL2Components.device_routing_panel
                  bgp_peers={@streams.device_routing_bgp}
                  igp_adjacencies={@streams.device_routing_igp}
                  bfd_sessions={@streams.device_routing_bfd}
                  l2vpn_services={@streams.device_routing_l2vpn}
                  pages={Map.get(assigns, :routing_pages, %{})}
                  has_next={Map.get(assigns, :routing_has_next, %{})}
                  row_counts={Map.get(assigns, :routing_row_counts, %{})}
                  errors={Map.get(assigns, :routing_errors, %{})}
                />
              </div>

              <div :if={@active_tab == "flows" and (@has_flows or @details_loading)}>
                <.flows_tab_content
                  timezone={@current_scope.user.timezone}
                  flows={@device_flows}
                  error={@flows_error}
                  pagination={@flows_pagination}
                  pagination_page={Map.get(assigns, :pagination_page, 1)}
                  rdns_map={@rdns_map}
                  geo_iso2_map={@geo_iso2_map}
                  device_uid={@device_uid}
                  query={QueryData.default_flows_query(@device_uid)}
                  limit={@flows_limit}
                  flow_stats={@flow_stats}
                  loading={
                    DeviceTabRuntime.tab_content_loading?(
                      @flows_loading,
                      @details_loading,
                      @device_flows
                    )
                  }
                  flow_stats_loading={@flow_stats_loading}
                  sparkline_json={@flow_sparkline_json}
                  proto_json={@flow_proto_json}
                  flow_chart_keys_json={@flow_chart_keys_json}
                  flow_chart_points_json={@flow_chart_points_json}
                  top_talkers_json={@flow_top_talkers_json}
                  top_destinations_json={@flow_top_destinations_json}
                  top_peers_json={@flow_top_peers_json}
                  top_ports_json={@flow_top_ports_json}
                  top_protocols_json={@flow_top_protocols_json}
                  facets={@flow_facets}
                  active_facets={@flow_active_facets}
                  active_topn={@flow_active_topn}
                  zoom_range={@flow_zoom_range}
                />
              </div>
              <!-- Logs Tab Content -->
              <div :if={@active_tab == "logs" and @has_logs}>
                <.device_logs_tab_content
                  logs={@device_logs}
                  error={@logs_error}
                  loading={@logs_loading}
                  pagination={@logs_pagination}
                  pagination_page={Map.get(assigns, :pagination_page, 1)}
                  device_uid={@device_uid}
                  query={QueryData.default_logs_query(@device_uid)}
                  limit={@logs_limit}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                />
              </div>

              <!-- SNMP Traps Tab Content -->
              <div :if={@active_tab == "snmp_traps" and @has_snmp_traps}>
                <.snmp_traps_tab_content
                  traps={@device_snmp_traps}
                  error={@snmp_traps_error}
                  loading={@snmp_traps_loading}
                  pagination={@snmp_traps_pagination}
                  pagination_page={Map.get(assigns, :pagination_page, 1)}
                  device_uid={@device_uid}
                  query={SnmpTrapData.observability_snmp_query(@device_uid, get_device_ip(@results))}
                  limit={@logs_limit}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                />
              </div>

              <!-- Events Tab Content -->
              <div :if={@active_tab == "events"}>
                <div class="rounded-xl border border-sr-line bg-sr-surface">
                  <div class="px-4 py-3 border-b border-sr-line flex items-center justify-between gap-3">
                    <div class="flex items-center gap-2">
                      <.icon name="hero-bolt" class="size-4 text-sr-brand" />
                      <span class="text-sm font-semibold">Device Events</span>
                    </div>
                    <.link
                      :if={@device_events_query}
                      navigate={ObservabilityPaths.path("events", q: @device_events_query)}
                      class="text-xs text-sr-brand hover:underline"
                    >
                      View all in Observability →
                    </.link>
                  </div>
                  <div class="p-4">
                    <%= if @events_loading do %>
                      <div class="flex items-center gap-2 text-sm text-sr-muted">
                        <.ui_spinner size="sm" /> Loading events...
                      </div>
                    <% else %>
                      <div :if={is_binary(@events_error)} class="mb-3 text-xs text-error">
                        {@events_error}
                      </div>
                      <%= if @device_events == [] do %>
                        <div class="text-sm text-sr-muted">No events found for this device.</div>
                      <% else %>
                        <div class="sr-ui-table-shell">
                          <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
                            <thead>
                              <tr>
                                <th class="w-40">Time</th>
                                <th class="w-24">Severity</th>
                                <th>Title</th>
                                <th class="w-20 text-right"></th>
                              </tr>
                            </thead>
                            <tbody>
                              <tr :for={{event, index} <- Enum.with_index(@device_events)}>
                                <td class="whitespace-nowrap text-xs font-mono">
                                  <.user_time
                                    id={"device-event-#{index}-timestamp"}
                                    value={
                                      Map.get(event, "time") || Map.get(event, "event_timestamp") ||
                                        Map.get(event, "timestamp")
                                    }
                                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                                    style={:compact}
                                  />
                                </td>
                                <td class="whitespace-nowrap text-xs">
                                  {Map.get(event, "severity") || "—"}
                                </td>
                                <td
                                  class="text-xs truncate max-w-[42rem]"
                                  title={EventsData.event_title(event)}
                                >
                                  {EventsData.event_title(event)}
                                </td>
                                <td class="text-right">
                                  <.ui_button
                                    :if={is_binary(Map.get(event, "id"))}
                                    navigate={~p"/events/#{Map.get(event, "id")}"}
                                    size="xs"
                                    variant="ghost"
                                  >
                                    Details
                                  </.ui_button>
                                </td>
                              </tr>
                            </tbody>
                          </table>
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>
              </div>

              <!-- Alerts Tab Content -->
              <div :if={@active_tab == "alerts"}>
                <div class="rounded-xl border border-sr-line bg-sr-surface">
                  <div class="px-4 py-3 border-b border-sr-line flex items-center justify-between gap-3">
                    <div class="flex items-center gap-2">
                      <.icon name="hero-bell-alert" class="size-4 text-sr-brand" />
                      <span class="text-sm font-semibold">Device Alerts</span>
                    </div>
                    <.link
                      navigate={
                        ObservabilityPaths.path("alerts", q: "in:alerts device_uid:#{@device_uid}")
                      }
                      class="text-xs text-sr-brand hover:underline"
                    >
                      View all in Observability →
                    </.link>
                  </div>
                  <div class="p-4">
                    <%= if @alerts_loading do %>
                      <div class="flex items-center gap-2 text-sm text-sr-muted">
                        <.ui_spinner size="sm" /> Loading alerts...
                      </div>
                    <% else %>
                      <div :if={is_binary(@alerts_error)} class="mb-3 text-xs text-error">
                        {@alerts_error}
                      </div>
                      <%= if @device_alerts == [] do %>
                        <div class="text-sm text-sr-muted">No alerts found for this device.</div>
                      <% else %>
                        <div class="sr-ui-table-shell">
                          <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
                            <thead>
                              <tr>
                                <th class="w-40">Time</th>
                                <th class="w-24">Severity</th>
                                <th class="w-24">Status</th>
                                <th>Title</th>
                                <th class="w-20 text-right"></th>
                              </tr>
                            </thead>
                            <tbody>
                              <tr :for={{alert, index} <- Enum.with_index(@device_alerts)}>
                                <td class="whitespace-nowrap text-xs font-mono">
                                  <.user_time
                                    id={"device-alert-#{index}-timestamp"}
                                    value={alert.triggered_at || alert.created_at}
                                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                                    style={:compact}
                                  />
                                </td>
                                <td class="whitespace-nowrap text-xs">
                                  {alert.severity || "—"}
                                </td>
                                <td class="whitespace-nowrap text-xs">
                                  {alert.status || "—"}
                                </td>
                                <td class="text-xs truncate max-w-[42rem]" title={alert.title || ""}>
                                  {alert.title || "—"}
                                </td>
                                <td class="text-right">
                                  <.ui_button
                                    :if={not is_nil(alert.id)}
                                    navigate={~p"/alerts/#{alert.id}"}
                                    size="xs"
                                    variant="ghost"
                                  >
                                    Details
                                  </.ui_button>
                                </td>
                              </tr>
                            </tbody>
                          </table>
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>
              </div>

              <div :if={@active_tab == "profiles" and @sysmon_presence}>
                <div class="grid grid-cols-1 gap-4">
                  <.sysmon_profile_card
                    :if={is_map(@sysmon_profile_info)}
                    profile_info={@sysmon_profile_info}
                    available_profiles={@available_profiles}
                    device_uid={@device_uid}
                  />
                </div>
              </div>

              <div :if={
                @active_tab == "active-fingerprint" and can_view_active_fingerprint?(@current_scope)
              }>
                <.active_fingerprint_tab_content
                  device_row={@device_row}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                />
              </div>

              <div :if={@active_tab == "process-listeners"}>
                <.process_listeners_tab_content
                  device_row={@device_row}
                  search={@process_listeners_search}
                  page={@process_listeners_page}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                />
              </div>

              <.mtr_tab_content
                :if={@active_tab == "mtr"}
                device_uid={@device_uid}
                fallback_target={get_device_ip(@results)}
                traces={@mtr_traces}
                recent_traces={@mtr_recent_traces}
                pending_jobs={@mtr_pending_jobs}
                trends={@mtr_trends}
                total_count={@mtr_total_count}
                coverage={@mtr_coverage}
                retention_status={@mtr_retention_status}
                page={@mtr_page}
                page_size={@mtr_page_size}
                timezone={@current_scope.user.timezone || "Etc/UTC"}
                can_run_mtr={can_run_mtr?(@current_scope)}
              />

              <div :if={@active_tab == "health"}>
                <.health_tab_panel
                  resources={@hardware_resources}
                  sensors={@hardware_sensors}
                />
              </div>

              <div :if={@active_tab == "hardware_inventory"}>
                <.inventory_tab_panel entities={@hardware_entities} />
              </div>
            </div>
          </div>
        </div>
      </div>

      <.mtr_trace_modal
        show={@show_mtr_trace_modal}
        trace={@selected_mtr_trace}
        hops={@selected_mtr_hops}
        timezone={@current_scope.user.timezone || "Etc/UTC"}
      />

      <%!-- Interfaces Bulk Edit Modal --%>
      <.interfaces_bulk_edit_modal
        :if={@show_interfaces_bulk_edit}
        form={@interfaces_bulk_edit_form}
        selected_count={MapSet.size(@selected_interfaces)}
        interface_metrics_busy={@interface_metrics_busy}
        can_enable_metrics={
          not MapSet.disjoint?(
            @selected_interfaces,
            InterfaceData.metrics_editable_uids(@network_interfaces, true)
          )
        }
        can_disable_metrics={
          not MapSet.disjoint?(
            @selected_interfaces,
            InterfaceData.metrics_editable_uids(@network_interfaces, false)
          )
        }
      />

      <.northbound_action_modal
        :if={@show_northbound_interface_action_modal}
        id="northbound_interface_action_modal"
        title="Run Interface Action"
        subtitle={"#{MapSet.size(@selected_interfaces)} selected interface(s)"}
        form={@northbound_interface_action_form}
        actions={@northbound_interface_actions}
        action={@northbound_interface_launch_action}
        error={@northbound_interface_action_error}
        close_event="close_northbound_interface_action_modal"
        change_event="northbound_interface_action_change"
        submit_event="launch_northbound_interface_action"
      />
    </Layouts.app>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:mono, :boolean, default: false)

  def kv_inline(assigns) do
    ~H"""
    <div class="flex items-start gap-2">
      <span class="shrink-0 text-sr-muted">{@label}:</span>
      <span class={[
        "min-w-0 flex-1 break-words whitespace-normal text-sr-ink",
        @mono && "font-mono text-xs"
      ]}>
        {format_value(@value)}
      </span>
    </div>
    """
  end

  defp format_value(nil), do: "—"
  defp format_value(""), do: "—"
  defp format_value(v) when is_binary(v), do: v
  defp format_value(v), do: to_string(v)

  defp can_manage_device?(scope), do: RBAC.can?(scope, "devices.update")

  defp can_console_device?(scope) do
    RBAC.can?(scope, "devices.console.open") and
      RBAC.can?(scope, "devices.console.credentials.use")
  end

  defp can_run_mtr?(scope), do: RBAC.can?(scope, "scans.execute")
  defp can_run_ansible?(scope), do: RBAC.can?(scope, "ansible.runs.launch")
  defp can_view_active_fingerprint?(scope), do: RBAC.can?(scope, "networks.sweeps.banner_grab")
  defp can_launch_northbound_actions?(scope), do: RBAC.can?(scope, "northbound.actions.launch")

  defp can_probe_gnmi?(scope) do
    RBAC.can?(scope, "settings.networks.manage") or
      RBAC.can?(scope, "scans.execute") or
      RBAC.can?(scope, "devices.update")
  end

  defp can_manage_gnmi?(scope), do: RBAC.can?(scope, "settings.networks.manage")

  defp device_has_agent?(%{} = row) do
    case Map.get(row, "agent_id") || Map.get(row, :agent_id) do
      value when is_binary(value) -> String.trim(value) != ""
      _ -> false
    end
  end

  defp device_has_agent?(_row), do: false

  defp software_tab_visible?(device_row, assigns) do
    # Show the agent-only Software tab when the device actually hosts an agent (the
    # ocsf_agents linkage flag, same signal as the bolt badge) or when there is real
    # software-inventory data / an inventory error for it — never just because a device
    # row loaded (the old `is_map(device_row)` clause made this true for every device,
    # so routers like farm01/tonka01 wrongly showed the tab).
    DeviceStateData.agent?(device_row) or
      assigns.software.has_inventory or
      is_binary(assigns.software.error)
  end

  defp sysmon_metrics_visible?(assigns) do
    Map.get(assigns, :sysmon_presence, false)
  end

  defp get_device_ip(results) do
    case List.first(Enum.filter(results, &is_map/1)) do
      nil -> nil
      row -> Map.get(row, "ip")
    end
  end

  defp interfaces_badge_count(interfaces, _probe_count) when is_list(interfaces) and interfaces != [] do
    length(interfaces)
  end

  defp interfaces_badge_count(_interfaces, probe_count) when is_integer(probe_count) and probe_count > 0 do
    probe_count
  end

  defp interfaces_badge_count(_interfaces, _probe_count), do: nil

  defp guests_badge_count(%{guests: guests}) when is_list(guests) and guests != [], do: length(guests)
  defp guests_badge_count(_summary), do: nil

  defp process_listeners_badge_count(device_row) when is_map(device_row) do
    case Listeners.process_listener_snapshot(device_row).entries do
      [_ | _] = entries ->
        length(entries)

      _ ->
        case Listeners.process_listener_summary_entry_count(device_row) do
          count when is_integer(count) and count > 0 -> count
          _ -> nil
        end
    end
  end

  defp events_badge_count(events) when is_list(events) and events != [] do
    capped_list_count(length(events), EventsData.limit())
  end

  defp events_badge_count(_events), do: nil

  defp alerts_badge_count(%{open_alerts_count: count}, _device_alerts) when is_integer(count) do
    count
  end

  defp alerts_badge_count(_summary, device_alerts) when is_list(device_alerts) do
    open_count =
      Enum.count(device_alerts, fn alert ->
        is_map(alert) and Map.get(alert, :status) in [:pending, :acknowledged, :escalated]
      end)

    cond do
      open_count == 0 -> nil
      length(device_alerts) >= AlertsData.limit() and open_count >= AlertsData.limit() -> "#{AlertsData.limit()}+"
      true -> open_count
    end
  end

  defp alerts_badge_count(_summary, _device_alerts), do: nil

  defp logs_badge_count(logs, pagination) when is_list(logs) and logs != [] do
    count = length(logs)

    case is_map(pagination) && Map.get(pagination, "next_cursor") do
      cursor when is_binary(cursor) and cursor != "" -> "#{count}+"
      _ -> count
    end
  end

  defp logs_badge_count(_logs, _pagination), do: nil

  defp capped_list_count(count, limit) when count >= limit, do: "#{limit}+"
  defp capped_list_count(count, _limit) when count > 0, do: count
  defp capped_list_count(_count, _limit), do: nil
end
