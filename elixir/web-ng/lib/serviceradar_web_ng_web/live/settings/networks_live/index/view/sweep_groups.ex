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
          <table class={ui_table_class(size: "sm", class: "sr-sweep-groups-table w-full")}>
            <thead>
              <tr class="text-[0.6875rem] uppercase tracking-wide text-sr-muted">
                <th class="w-[68px]">Status</th>
                <th>Name</th>
                <th class="w-[104px]">Schedule</th>
                <th class="max-w-[160px]">Agent</th>
                <th class="w-[122px]">Lease</th>
                <th class="w-[116px]">Last Run</th>
                <th class="max-w-[152px]">Run Status</th>
                <th class="w-[88px] text-right">Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@groups == []}>
                <td colspan="8" class="text-center text-sr-muted py-8">
                  No sweep groups configured. Create one to start scanning your network.
                </td>
              </tr>
              <%= for group <- @groups do %>
                <% agent_summary = agent_assignment_summary(group.agent_ids, @summary_agents) %>
                <tr class="hover:bg-sr-subtle/40">
                  <td>
                    <button
                      type="button"
                      phx-click="toggle_group"
                      phx-value-id={group.id}
                      title={
                        if group.enabled,
                          do: "Enabled — click to disable",
                          else: "Disabled — click to enable"
                      }
                      aria-label={
                        if group.enabled,
                          do: "Disable #{group.name}",
                          else: "Enable #{group.name}"
                      }
                      class={[
                        "inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-[0.6875rem] font-medium cursor-pointer transition-colors",
                        if(group.enabled,
                          do: "border-success/30 bg-success/10 text-success",
                          else: "border-sr-line bg-sr-subtle/60 text-sr-muted"
                        )
                      ]}
                    >
                      <span class={"size-1.5 rounded-full #{if group.enabled, do: "bg-success", else: "bg-sr-muted/40"}"}></span>
                      <span>{if group.enabled, do: "On", else: "Off"}</span>
                    </button>
                  </td>
                  <td class="min-w-[150px] max-w-[260px]">
                    <div class="flex flex-wrap items-center gap-1.5">
                      <.link
                        navigate={~p"/settings/networks/groups/#{group.id}"}
                        class="font-medium leading-tight hover:text-sr-brand"
                      >
                        {group.name}
                      </.link>
                      <span
                        class="inline-flex items-center rounded bg-sr-subtle px-1.5 py-0.5 font-mono text-[0.625rem] text-sr-muted"
                        title={"Partition: #{group.partition}"}
                      >
                        {group.partition}
                      </span>
                    </div>
                    <p
                      :if={group.description}
                      title={group.description}
                      class="mt-0.5 text-xs text-sr-muted truncate max-w-[240px]"
                    >
                      {group.description}
                    </p>
                  </td>
                  <td class="font-mono text-xs whitespace-nowrap">
                    {format_schedule(group)}
                  </td>
                  <td
                    class="text-xs text-sr-muted max-w-[160px] break-words leading-tight"
                    data-sweep-group-assignment={group.id}
                    title={agent_summary}
                  >
                    <span class="line-clamp-2">{agent_summary}</span>
                  </td>
                  <td class="text-xs align-middle" data-sweep-lease-horizon={group.id}>
                    <LeaseHorizons.summary horizons={Map.get(@lease_horizons, group.id, [])} />
                  </td>
                  <td class="text-xs text-sr-muted leading-tight">
                    <.user_time
                      id={"settings-sweep-group-#{group.id}-last-run-at"}
                      value={group_last_run_at(group)}
                      timezone={@timezone}
                      style={:compact}
                      fallback="Never"
                    />
                  </td>
                  <td class="text-xs max-w-[152px] break-words leading-tight">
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
                    <div class="flex items-center justify-end gap-0.5">
                      <.ui_button
                        :if={@can_manage_networks}
                        id={"run-sweep-group-#{group.id}"}
                        variant="ghost"
                        size="xs"
                        phx-click="run_sweep_group"
                        phx-value-id={group.id}
                        title="Run sweep group now"
                      >
                        <.icon name="hero-play" class="size-3.5" />
                      </.ui_button>
                      <.link navigate={~p"/settings/networks/groups/#{group.id}/edit"}>
                        <.ui_button variant="ghost" size="xs" title="Edit sweep group">
                          <.icon name="hero-pencil" class="size-3.5" />
                        </.ui_button>
                      </.link>
                      <.ui_button
                        variant="ghost"
                        size="xs"
                        phx-click="delete_group"
                        phx-value-id={group.id}
                        title="Delete sweep group"
                        data-confirm={sweep_group_delete_confirm_message(group.execution_count)}
                      >
                        <.icon name="hero-trash" class="size-3.5" />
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
