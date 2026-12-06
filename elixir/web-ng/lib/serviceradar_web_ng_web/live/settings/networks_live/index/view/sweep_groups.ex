defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.SweepGroups do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Settings.NetworksLive.ActiveScansComponents,
    only: [group_last_run_at: 1, persisted_sweep_command_status: 1]

  import ServiceRadarWebNGWeb.Settings.NetworksLive.FormComponents
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.CommandStatus
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Messages, only: [sweep_group_delete_confirm_message: 1]

  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.LeaseHorizons

  attr :groups, :list, required: true
  attr :availability_transition_events, :boolean, default: nil
  attr :summary_agents, :map, default: %{}
  attr :lease_horizons, :map, default: %{}
  attr :sweep_command_statuses, :map, default: %{}
  attr :can_manage_networks, :boolean, default: false
  attr :timezone, :string, required: true

  def render(assigns) do
    emitting_group_count =
      Enum.count(assigns.groups, &(Map.get(&1, :emit_availability_events) == true))

    assigns = assign(assigns, :emitting_group_count, emitting_group_count)

    ~H"""
    <div class="space-y-4">
      <.ui_panel
        :if={is_boolean(@availability_transition_events)}
        id="availability-transition-events-panel"
      >
        <div class="flex flex-wrap items-start justify-between gap-4">
          <div class="space-y-1.5 max-w-3xl">
            <div class="flex items-center gap-2">
              <div class="text-sm font-semibold text-sr-ink">Device Availability Events</div>
              <.ui_badge
                id="availability-transition-events-status"
                variant={if @availability_transition_events, do: "success", else: "ghost"}
                size="xs"
              >
                {if @availability_transition_events, do: "Enabled", else: "Disabled"}
              </.ui_badge>
            </div>
            <p class="text-xs text-sr-muted">
              Emit <code class="bg-sr-subtle px-1 rounded">device.unavailable</code>
              and <code class="bg-sr-subtle px-1 rounded">device.available</code>
              events when merged device availability changes (from sweeps, hypervisors, or agents) so
              alert rules and notification routes can fire. Sweep-decided transitions also require
              enabling <span class="font-medium text-sr-ink">Emit availability events</span>
              on the sweep group.
            </p>
            <p
              :if={not @availability_transition_events and @emitting_group_count > 0}
              id="availability-transition-events-muted-warning"
              class="text-xs text-[var(--color-warning)]"
            >
              {@emitting_group_count} sweep group(s) have availability events enabled, but
              deployment-wide availability events are disabled. Enable this setting to publish
              availability alerts and notifications.
            </p>
          </div>
          <div :if={@can_manage_networks} class="shrink-0">
            <.ui_button
              id="toggle-availability-transition-events"
              type="button"
              phx-click="toggle_availability_transition_events"
              variant={if @availability_transition_events, do: "ghost", else: "primary"}
              size="sm"
            >
              {if @availability_transition_events, do: "Disable Events", else: "Enable Events"}
            </.ui_button>
          </div>
        </div>
      </.ui_panel>

      <.ui_panel>
        <:header>
          <div class="flex items-center justify-between w-full">
            <div>
              <div class="text-sm font-semibold">Sweep Groups</div>
              <p class="text-xs text-sr-muted">
                {length(@groups)} group(s) configured
              </p>
            </div>
            <.link navigate={~p"/settings/networks/groups/new"}>
              <.ui_button variant="primary" size="sm">
                <.icon name="hero-plus" class="size-4" /> New Group
              </.ui_button>
            </.link>
          </div>
        </:header>

        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "sm")}>
            <thead>
              <tr class="text-xs uppercase tracking-wide text-sr-muted">
                <th>Status</th>
                <th>Name</th>
                <th>Schedule</th>
                <th>Partition</th>
                <th>Agent</th>
                <th>Lease Horizon</th>
                <th>Last Run</th>
                <th>Run Status</th>
                <th>Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@groups == []}>
                <td colspan="9" class="text-center text-sr-muted py-8">
                  No sweep groups configured. Create one to start scanning your network.
                </td>
              </tr>
              <%= for group <- @groups do %>
                <tr class="hover:bg-sr-subtle/40">
                  <td>
                    <button
                      phx-click="toggle_group"
                      phx-value-id={group.id}
                      class="flex items-center gap-1.5 cursor-pointer"
                    >
                      <span class={"size-2 rounded-full #{if group.enabled, do: "bg-success", else: "bg-sr-muted/30"}"}></span>
                      <span class="text-xs">{if group.enabled, do: "Enabled", else: "Disabled"}</span>
                    </button>
                  </td>
                  <td>
                    <.link
                      navigate={~p"/settings/networks/groups/#{group.id}"}
                      class="font-medium hover:text-sr-brand"
                    >
                      {group.name}
                    </.link>
                    <p :if={group.description} class="text-xs text-sr-muted truncate max-w-xs">
                      {group.description}
                    </p>
                  </td>
                  <td class="font-mono text-xs">
                    {format_schedule(group)}
                  </td>
                  <td class="text-xs">
                    {group.partition}
                  </td>
                  <td
                    class="text-xs text-sr-muted"
                    data-sweep-group-assignment={group.id}
                  >
                    {agent_assignment_summary(group.agent_ids, @summary_agents)}
                  </td>
                  <td class="text-xs" data-sweep-lease-horizon={group.id}>
                    <LeaseHorizons.summary horizons={Map.get(@lease_horizons, group.id, [])} />
                  </td>
                  <td class="text-xs text-sr-muted">
                    <.user_time
                      id={"settings-sweep-group-#{group.id}-last-run-at"}
                      value={group_last_run_at(group)}
                      timezone={@timezone}
                      style={:compact}
                      fallback="Never"
                    />
                  </td>
                  <td class="text-xs">
                    <%= if status =
                           Map.get(@sweep_command_statuses, group.id) ||
                             persisted_sweep_command_status(group) do %>
                      <div id={"sweep-command-status-#{group.id}"} aria-live="polite">
                        <.ui_badge variant={command_status_variant(status)} size="xs">
                          {command_status_label(status)}
                        </.ui_badge>
                        <div
                          :if={Map.has_key?(status, :members)}
                          class="mt-1 space-y-0.5 text-[0.6875rem] text-sr-muted"
                        >
                          <div
                            :for={
                              member <-
                                status
                                |> Map.get(:members, %{})
                                |> Map.values()
                                |> Enum.sort_by(& &1.agent_id)
                            }
                            id={"sweep-command-member-#{member.command_id}"}
                          >
                            <span class="font-mono">{member.agent_id}</span>: {command_status_label(
                              member
                            )}
                          </div>
                          <div
                            :for={
                              {agent_id, failure} <-
                                status |> Map.get(:failures, %{}) |> Enum.sort_by(&elem(&1, 0))
                            }
                            id={"sweep-command-failure-#{group.id}-#{agent_id}"}
                            class="text-error"
                          >
                            <span class="font-mono">{agent_id}</span>: {format_sweep_failure_reason(
                              failure.reason
                            )}
                          </div>
                          <div
                            :if={
                              Map.get(status, :dispatch_error) &&
                                map_size(Map.get(status, :failures, %{})) == 0
                            }
                            id={"sweep-command-dispatch-error-#{group.id}"}
                            class="text-error"
                          >
                            {format_sweep_failure_reason(status.dispatch_error)}
                          </div>
                        </div>
                      </div>
                    <% else %>
                      <span class="text-xs text-sr-muted">—</span>
                    <% end %>
                  </td>
                  <td>
                    <div class="flex items-center gap-1">
                      <.ui_button
                        :if={@can_manage_networks}
                        id={"run-sweep-group-#{group.id}"}
                        variant="ghost"
                        size="xs"
                        phx-click="run_sweep_group"
                        phx-value-id={group.id}
                      >
                        <.icon name="hero-play" class="size-3" />
                      </.ui_button>
                      <.link navigate={~p"/settings/networks/groups/#{group.id}/edit"}>
                        <.ui_button variant="ghost" size="xs">
                          <.icon name="hero-pencil" class="size-3" />
                        </.ui_button>
                      </.link>
                      <.ui_button
                        variant="ghost"
                        size="xs"
                        phx-click="delete_group"
                        phx-value-id={group.id}
                        data-confirm={sweep_group_delete_confirm_message(group.execution_count)}
                      >
                        <.icon name="hero-trash" class="size-3" />
                      </.ui_button>
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </.ui_panel>
    </div>
    """
  end
end
