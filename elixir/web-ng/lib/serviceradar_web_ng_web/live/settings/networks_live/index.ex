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
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MtrJobs
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage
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
      connected? = connected?(socket)
      can_view_mtr? = can_view_mtr_jobs?(scope)

      loaded =
        if connected? do
          base_loaders = [
            sweep_groups: fn -> load_sweep_groups(scope) end,
            sweep_profiles: fn -> load_sweep_profiles(scope) end,
            running_executions: fn -> load_running_executions(scope) end,
            recent_executions: fn -> load_recent_executions(scope) end,
            mapper_jobs: fn -> load_mapper_jobs(scope) end,
            availability_transition_events: fn -> load_availability_transition_events(scope) end
          ]

          loaders =
            if can_view_mtr? do
              base_loaders ++
                [
                  mtr_running: fn -> MtrJobs.load_running(scope) end,
                  mtr_recent: fn -> MtrJobs.load_recent(scope) end
                ]
            else
              base_loaders
            end

          loaders
          |> Task.async_stream(
            fn {key, fun} -> {key, fun.()} end,
            max_concurrency: 4,
            ordered: true,
            timeout: :infinity
          )
          |> Map.new(fn {:ok, pair} -> pair end)
        else
          %{
            sweep_groups: [],
            sweep_profiles: [],
            running_executions: [],
            recent_executions: [],
            mapper_jobs: [],
            availability_transition_events: nil
          }
        end

      sweep_groups = loaded.sweep_groups

      sweep_group_summary_agents =
        if connected? and socket.assigns.live_action == :index do
          load_sweep_group_summary_agents(scope, sweep_groups)
        else
          %{}
        end

      if connected? do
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
        |> assign(:availability_transition_events, loaded.availability_transition_events)
        |> assign(:sweep_group_summary_agents, sweep_group_summary_agents)
        |> assign(:sweep_lease_horizons, %{})
        |> assign(:sweep_deleted_devices_found, nil)
        |> assign(:sweep_lease_agents, %{})
        |> assign(:sweep_profiles, loaded.sweep_profiles)
        |> assign(:running_executions, loaded.running_executions)
        |> assign(:recent_executions, loaded.recent_executions)
        |> assign(:execution_progress, %{})
        |> then(fn s ->
          if connected? and can_view_mtr? do
            assign_loaded_mtr_jobs(s, loaded.mtr_running, loaded.mtr_recent)
          else
            assign_mtr_jobs(s, scope, load?: false)
          end
        end)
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
        |> assign(:mapper_jobs, loaded.mapper_jobs)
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
      if connected?(socket) do
        SRQLQueryPanel.sync_query(socket, params, uri, @srql_entities, "sweep_groups",
          fallback_path: fallback_path,
          default_limit: 50,
          max_limit: 100
        )
      else
        socket
        |> SRQLQueryPanel.init_srql("sweep_groups", default_limit: 50, builder_available: false)
        |> SRQLPage.sync_from_params(params, uri,
          fallback_path: fallback_path,
          default_limit: 50,
          max_limit: 100
        )
        |> update(:srql, &Map.put(&1, :loading, false))
      end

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
