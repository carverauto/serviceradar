defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index do
  @moduledoc """
  LiveView for managing network sweep configuration.

  Provides UI for:
  - Sweep Groups: User-configured scan jobs with schedules and targeting
  - Scanner Profiles: Admin-managed scan configuration templates
  - Active Scans: Real-time view of running sweeps

  Inventory Cleanup was a tab here until it became its own page; a request for
  the old `?tab=cleanup` deep link is sent to `/settings/networks/inventory-cleanup`.
  """
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Data
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Executions
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperForms

  alias ServiceRadar.AgentCommands.PubSub, as: AgentCommandsPubSub
  alias ServiceRadar.SweepJobs.SweepPubSub
  alias ServiceRadarWebNGWeb.Live.Settings.NetworksLive.AgentPicker
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Actions
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Events
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Infos
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View
  alias ServiceRadarWebNGWeb.SRQLQueryPanel

  @refresh_interval to_timeout(second: 15)
  @supported_tabs ~w(groups profiles active_scans)
  @srql_entities ~w(sweep_groups sweep_profiles sweep_executions sweep_results sweep_coverage device_sweep_overlap)

  @doc "In-page tab query parameter values handled by this LiveView."
  @spec supported_tabs() :: [String.t()]
  def supported_tabs, do: @supported_tabs

  @impl true
  # Log lines, docs and bookmarks still point at the retired tab.
  def mount(%{"tab" => "cleanup"}, _session, socket) do
    {:ok, push_navigate(socket, to: ~p"/settings/networks/inventory-cleanup")}
  end

  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    can_manage_networks = can_manage_networks?(scope)

    if can_manage_networks do
      sweep_groups = load_sweep_groups(scope)

      sweep_group_summary_agents =
        if connected?(socket) and socket.assigns.live_action == :index do
          load_sweep_group_summary_agents(scope, sweep_groups)
        else
          %{}
        end

      sweep_lease_horizons =
        if connected?(socket) and socket.assigns.live_action == :index do
          load_sweep_group_lease_horizons(sweep_groups)
        else
          %{}
        end

      availability_transition_events =
        if connected?(socket) do
          load_availability_transition_events(scope)
        end

      if connected?(socket) do
        SweepPubSub.subscribe()
        AgentCommandsPubSub.subscribe()
        :timer.send_interval(@refresh_interval, self(), :refresh_active_scans)
      end

      socket =
        socket
        |> assign(:page_title, "Network Sweeps")
        |> assign(:current_path, "/settings/networks")
        |> assign(:active_tab, :groups)
        |> assign(:sweep_groups, sweep_groups)
        |> assign(:availability_transition_events, availability_transition_events)
        |> assign(:sweep_group_summary_agents, sweep_group_summary_agents)
        |> assign(:sweep_lease_horizons, sweep_lease_horizons)
        |> assign(:sweep_deleted_devices_found, nil)
        |> assign(:sweep_lease_agents, %{})
        |> assign(:sweep_profiles, load_sweep_profiles(scope))
        |> assign(:running_executions, load_running_executions(scope))
        |> assign(:recent_executions, load_recent_executions(scope))
        |> assign(:execution_progress, %{})
        |> assign_mtr_jobs(scope, load?: connected?(socket))
        |> assign(:active_scans_filter, :all)
        |> assign(:mtr_refresh_pending, false)
        |> assign(:selected_group, nil)
        |> assign(:selected_profile, nil)
        |> assign(:show_form, nil)
        |> assign(:ash_form, nil)
        |> assign(:form, nil)
        |> assign(:target_device_count, nil)
        |> assign(:builder_open, false)
        |> assign(:builder, ServiceRadarWebNGWeb.Settings.NetworksLive.TargetBuilder.default_builder_state())
        |> assign(:builder_sync, true)
        |> assign(:last_target_query, nil)
        |> assign(:show_mapper_form, nil)
        |> assign(:mapper_jobs, load_mapper_jobs(scope))
        |> assign(:mapper_agents, [])
        |> assign(:agent_picker, AgentPicker.new([]))
        |> assign(:agent_picker_open, false)
        |> assign(:agent_picker_selected_rows, [])
        |> assign(:agent_picker_summary_agent, nil)
        |> assign(:can_manage_networks, can_manage_networks)
        |> assign(:can_run_sweeps, can_run_sweeps?(scope))
        |> assign(:mapper_job, nil)
        |> assign(:mapper_form, nil)
        |> assign(:mapper_unifi_credential_options, [])
        |> assign(:mapper_snmp_credential_options, [])
        |> assign(:mapper_seed_preview, nil)
        |> assign(:mapper_seeds_text, "")
        |> assign(:mapper_unifi_form, empty_unifi_form())
        |> assign(:mapper_unifi_present, false)
        |> assign(:mapper_mikrotik_form, empty_mikrotik_form())
        |> assign(:mapper_mikrotik_present, false)
        |> assign(:mapper_mikrotik, empty_mikrotik_fields())
        |> assign(:mapper_command_statuses, %{})
        |> assign(:sweep_command_statuses, %{})
        |> assign(:can_enable_banner_grab, can_enable_banner_grab?(scope))
        |> assign(:banner_preview_device_count, nil)
        |> SRQLQueryPanel.init_srql("sweep_groups", default_limit: 50, builder_available: false)

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "Not authorized to manage network settings")
       |> redirect(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket = Actions.apply_action(socket, socket.assigns.live_action, params)
    fallback_path = socket.assigns[:current_path] || "/settings/networks"

    socket =
      SRQLQueryPanel.sync_query(socket, params, uri, @srql_entities, "sweep_groups",
        fallback_path: fallback_path,
        default_limit: 50,
        max_limit: 100
      )

    {:noreply, socket}
  end

  @impl true
  def handle_event(event, params, socket), do: Events.handle_event(event, params, socket)

  @impl true
  def handle_async({:mapper_seed_preview, ref}, result, socket) do
    case socket.assigns.mapper_seed_preview do
      {:loading, ^ref} ->
        preview =
          case result do
            {:ok, preview} -> preview
            {:exit, _} -> {:error, "Could not load the preview. Check the query and retry."}
          end

        {:noreply, assign(socket, :mapper_seed_preview, preview)}

      _stale ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_info(message, socket), do: Infos.handle_info(message, socket)

  @impl true
  def render(assigns), do: View.render(assigns)
end
