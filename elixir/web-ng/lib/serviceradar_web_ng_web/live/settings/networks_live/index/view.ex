defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Settings.NetworksLive.FormComponents
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Executions, only: [merge_running_with_progress: 2]

  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.ActiveScans
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.Discovery
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.Navigation
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.Profiles
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.SweepGroups
  alias ServiceRadarWebNGWeb.Settings.Shell
  alias ServiceRadarWebNGWeb.SRQLQueryPanel

  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <Shell.settings_chrome
        current_path={@current_path}
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <SRQLQueryPanel.srql_query_panel
          :if={Map.get(assigns, :srql_query_active, false)}
          id="networks-srql-panel"
          srql={@srql}
          rows={Map.get(assigns, :srql_results, [])}
          selected_row={Map.get(assigns, :srql_selected_row)}
          clear_path={@current_path || "/settings/networks"}
          timezone={@current_scope.user.timezone || "Etc/UTC"}
          title="Network Sweep Query Results"
        />

        <div class="flex flex-wrap items-center justify-between gap-4">
          <div>
            <h1 class="text-2xl font-semibold text-sr-ink">{page_heading(@live_action)}</h1>
            <p class="text-sm text-sr-muted">
              {page_subheading(@live_action)}
            </p>
          </div>
        </div>

        <%= if discovery_action?(@live_action) do %>
          <div
            id="discovery-identity-policy-link"
            class="rounded-lg border border-sr-line bg-sr-surface px-4 py-3 text-xs text-sr-muted flex flex-wrap items-center justify-between gap-2"
          >
            <span>
              Topology endpoint identity promotion and sighting promotion policies are managed in Inventory Cleanup.
            </span>
            <.link
              navigate={~p"/settings/networks/inventory-cleanup"}
              class="font-medium text-sr-brand hover:underline"
            >
              Manage identity policy &rarr;
            </.link>
          </div>
          <Discovery.render
            jobs={@mapper_jobs}
            show_form={@show_mapper_form}
            form={@mapper_form}
            seeds_text={@mapper_seeds_text}
            seed_preview={@mapper_seed_preview}
            mapper_agents={@mapper_agents}
            unifi_credential_options={@mapper_unifi_credential_options}
            unifi_form={@mapper_unifi_form}
            unifi_present={@mapper_unifi_present}
            mikrotik={@mapper_mikrotik}
            snmp_credential_options={@mapper_snmp_credential_options}
            mapper_command_statuses={@mapper_command_statuses}
            can_manage_networks={@can_manage_networks}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />
        <% else %>
          <%= if @show_form in [:new_group, :edit_group] do %>
            <.group_form
              form={@form}
              show_form={@show_form}
              profiles={@sweep_profiles}
              agent_picker={@agent_picker}
              agent_picker_open={@agent_picker_open}
              agent_picker_selected_rows={@agent_picker_selected_rows}
              agent_picker_summary_agent={@agent_picker_summary_agent}
              target_device_count={@target_device_count}
              builder_open={@builder_open}
              builder_sync={@builder_sync}
              builder={@builder}
            />
          <% else %>
            <%= if @show_form in [:new_profile, :edit_profile] do %>
              <.profile_form
                form={@form}
                show_form={@show_form}
                can_enable_banner_grab={@can_enable_banner_grab}
                banner_preview_device_count={@banner_preview_device_count}
                banner_grab_draft={Map.get(assigns, :banner_grab_draft)}
              />
            <% else %>
              <%= if @show_form == :show_group do %>
                <.group_detail
                  group={@selected_group}
                  summary_agents={@sweep_group_summary_agents}
                  lease_horizons={Map.get(@sweep_lease_horizons, @selected_group.id, [])}
                  lease_agents={@sweep_lease_agents}
                  timezone={@current_scope.user.timezone || "Etc/UTC"}
                  deleted_devices_found={@sweep_deleted_devices_found}
                />
              <% else %>
                <Navigation.render
                  active_tab={@active_tab}
                  running_count={
                    length(merge_running_with_progress(@running_executions, @execution_progress)) +
                      length(@mtr_running)
                  }
                />

                <%= case @active_tab do %>
                  <% :groups -> %>
                    <SweepGroups.render
                      groups={@sweep_groups}
                      availability_transition_events={@availability_transition_events}
                      summary_agents={@sweep_group_summary_agents}
                      lease_horizons={@sweep_lease_horizons}
                      sweep_command_statuses={@sweep_command_statuses}
                      can_manage_networks={@can_manage_networks}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                    />
                  <% :profiles -> %>
                    <Profiles.render profiles={@sweep_profiles} />
                  <% :active_scans -> %>
                    <ActiveScans.render
                      running={merge_running_with_progress(@running_executions, @execution_progress)}
                      recent={@recent_executions}
                      groups={@sweep_groups}
                      execution_progress={@execution_progress}
                      mtr_running={@mtr_running}
                      mtr_recent={@mtr_recent}
                      can_view_mtr_jobs={@can_view_mtr_jobs}
                      filter={@active_scans_filter}
                      can_cancel_sweeps={@can_run_sweeps}
                      timezone={@current_scope.user.timezone || "Etc/UTC"}
                    />
                <% end %>
              <% end %>
            <% end %>
          <% end %>
        <% end %>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  # The discovery-jobs live_actions share this LiveView with the sweep-profile
  # ones; give them a distinct H1/subtitle so `/settings/networks` (Sweep
  # Profiles) and `/settings/networks/discovery` (Discovery Jobs) are not
  # visually identical.
  @discovery_actions [:discovery, :new_mapper_job, :edit_mapper_job]

  defp discovery_action?(action), do: action in @discovery_actions

  defp page_heading(action) when action in @discovery_actions, do: "Discovery Jobs"
  defp page_heading(_action), do: "Network Sweeps"

  defp page_subheading(action) when action in @discovery_actions,
    do: "View active discovery jobs, mapper runs, and trigger frequencies."

  defp page_subheading(_action), do: "Configure network discovery sweeps and scanner profiles."
end
