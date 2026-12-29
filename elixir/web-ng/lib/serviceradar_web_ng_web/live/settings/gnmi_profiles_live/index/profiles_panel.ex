defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.ProfilesPanel do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets

  attr :profiles, :list, required: true
  attr :assignments, :list, default: []
  attr :profile_target_counts, :map, default: %{}
  attr :syncing_kv, :boolean, default: false

  def profiles_panel(assigns) do
    assignment_counts = Enum.frequencies_by(assigns.assignments, & &1.profile_id)
    assigns = assign(assigns, :assignment_counts, assignment_counts)

    ~H"""
    <div class="space-y-4">
      <.ui_panel>
        <:header>
          <div class="flex flex-wrap items-center justify-between gap-3 w-full">
            <div>
              <div class="text-sm font-semibold">gNMI Telemetry Profiles</div>
              <p class="text-xs text-sr-muted">
                {length(@profiles)} profile(s) · Desired targets compile to NATS KV (<span class="font-mono">
                  serviceradar-gnmi-desired
                </span>)
              </p>
            </div>
            <div class="flex items-center gap-2">
              <.ui_button
                id="gnmi-sync-kv-button"
                type="button"
                variant="outline"
                size="sm"
                phx-click="sync_kv"
                disabled={@syncing_kv}
              >
                <.icon name="hero-arrow-path" class={["size-4", @syncing_kv && "animate-spin"]} />
                {if @syncing_kv, do: "Syncing...", else: "Sync to NATS KV"}
              </.ui_button>
              <.link navigate={~p"/settings/networks/gnmi/new"}>
                <.ui_button id="gnmi-new-profile-button" variant="primary" size="sm">
                  <.icon name="hero-plus" class="size-4" /> New Profile
                </.ui_button>
              </.link>
            </div>
          </div>
        </:header>

        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "sm")}>
            <thead>
              <tr class="text-xs uppercase tracking-wide text-sr-muted">
                <th>Status</th>
                <th>Name</th>
                <th>Preset</th>
                <th>Transport</th>
                <th>Target Query</th>
                <th>Pool</th>
                <th>Interval</th>
                <th>Targets</th>
                <th class="text-right">Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@profiles == []}>
                <td colspan="9" class="text-center text-sr-muted py-8">
                  No gNMI profiles configured. Create one to start streaming OpenConfig / AI Fabric telemetry.
                </td>
              </tr>
              <%= for profile <- @profiles do %>
                <% target_preview = Map.get(@profile_target_counts, profile.id) %>
                <% compiled_count = Map.get(@assignment_counts, profile.id, 0) %>
                <tr class="hover:bg-sr-subtle/40">
                  <td>
                    <div class="flex items-center gap-1.5">
                      <span class={[
                        "size-2 rounded-full",
                        if(profile.enabled, do: "bg-success", else: "bg-sr-muted/30")
                      ]}></span>
                      <span class="text-xs">{if profile.enabled, do: "Enabled", else: "Disabled"}</span>
                    </div>
                  </td>
                  <td>
                    <div class="flex items-center gap-2">
                      <.link
                        navigate={~p"/settings/networks/gnmi/#{profile.id}/edit"}
                        class="font-medium hover:text-sr-brand"
                      >
                        {profile.name}
                      </.link>
                      <.ui_badge
                        :if={
                          profile.enabled and is_nil(profile.credential_secret_id) and
                            is_nil(profile.credential_rule_id)
                        }
                        variant="ghost"
                        size="xs"
                        title="Uses rule-based gNMI credential matching if available"
                      >
                        Rule-matched cred
                      </.ui_badge>
                    </div>
                    <p :if={profile.description} class="text-xs text-sr-muted truncate max-w-xs">
                      {profile.description}
                    </p>
                  </td>
                  <td>
                    <.ui_badge variant={preset_variant(profile.preset)} size="xs">
                      {MetricsPresets.preset_label(profile.preset)}
                    </.ui_badge>
                  </td>
                  <td class="text-xs font-mono">
                    {format_mode(profile.connection_mode)} :{profile.port}
                  </td>
                  <td class="text-xs max-w-xs">
                    <code
                      class="font-mono text-[11px] bg-sr-subtle/50 px-1.5 py-0.5 rounded truncate block max-w-[200px]"
                      title={profile.target_query}
                    >
                      {profile.target_query}
                    </code>
                  </td>
                  <td class="text-xs font-mono">{profile.pool_id}</td>
                  <td class="text-xs font-mono">{profile.sample_interval_seconds}s</td>
                  <td>
                    <.ui_badge variant="ghost" size="xs">
                      {format_target_summary(target_preview, compiled_count)}
                    </.ui_badge>
                  </td>
                  <td>
                    <div class="flex items-center justify-end gap-1">
                      <.link navigate={~p"/settings/networks/gnmi/#{profile.id}/edit"}>
                        <.ui_button variant="ghost" size="xs" title="Edit profile">
                          <.icon name="hero-pencil" class="size-3" />
                        </.ui_button>
                      </.link>
                      <.ui_button
                        variant="ghost"
                        size="xs"
                        phx-click="toggle_profile"
                        phx-value-id={profile.id}
                        title={if profile.enabled, do: "Disable profile", else: "Enable profile"}
                      >
                        <.icon
                          name={if profile.enabled, do: "hero-pause-circle", else: "hero-play-circle"}
                          class="size-3"
                        />
                        <span class="ml-1">{if profile.enabled, do: "Disable", else: "Enable"}</span>
                      </.ui_button>
                      <.ui_button
                        variant="ghost"
                        size="xs"
                        phx-click="delete_profile"
                        phx-value-id={profile.id}
                        data-confirm="Delete this gNMI profile?"
                        title="Delete profile"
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

      <.ui_panel :if={@assignments != []}>
        <:header>
          <div class="flex items-center justify-between w-full">
            <div>
              <div class="text-sm font-semibold">Compiled Target Assignments</div>
              <p class="text-xs text-sr-muted">
                {length(@assignments)} target(s) projected across 128-block NATS KV leases
              </p>
            </div>
          </div>
        </:header>

        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "xs")}>
            <thead>
              <tr class="text-xs uppercase tracking-wide text-sr-muted">
                <th>Device</th>
                <th>Endpoint</th>
                <th>Pool / Block</th>
                <th>Mode</th>
                <th>Sync</th>
                <th>Gaps</th>
              </tr>
            </thead>
            <tbody>
              <%= for assignment <- @assignments do %>
                <tr class="hover:bg-sr-subtle/40">
                  <td class="font-mono text-xs">
                    <.link
                      navigate={~p"/devices/#{assignment.device_uid}"}
                      class="text-sr-brand hover:underline"
                    >
                      {assignment.device_uid}
                    </.link>
                  </td>
                  <td class="font-mono text-xs">{assignment.endpoint}</td>
                  <td class="font-mono text-xs">
                    {assignment.pool_id} · b{String.pad_leading(
                      Integer.to_string(assignment.block_id),
                      3,
                      "0"
                    )}
                  </td>
                  <td class="font-mono text-xs">{format_mode(assignment.connection_mode)}</td>
                  <td>
                    <.ui_badge variant={sync_variant(assignment.sync_status)} size="xs">
                      {assignment.sync_status}
                    </.ui_badge>
                    <p :if={assignment.redacted_error} class="text-[11px] text-error mt-0.5">
                      {assignment.redacted_error}
                    </p>
                  </td>
                  <td class="font-mono text-xs">{assignment.gap_count}</td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </.ui_panel>
    </div>
    """
  end

  defp preset_variant(:spectrum_x_roce), do: "info"
  defp preset_variant(:arista_sonic_optics), do: "primary"
  defp preset_variant(:standard_interface), do: "ghost"
  defp preset_variant(_), do: "ghost"

  defp sync_variant(:synced), do: "success"
  defp sync_variant(:failed), do: "error"
  defp sync_variant(:pending), do: "warning"
  defp sync_variant(_), do: "ghost"

  defp format_mode(:dial_out_grpctunnel), do: "dial-out (grpctunnel)"
  defp format_mode(:dial_in), do: "dial-in"
  defp format_mode(mode), do: to_string(mode)

  defp format_target_summary({:ok, preview}, compiled) when compiled > 0 do
    "#{preview} matched / #{compiled} compiled"
  end

  defp format_target_summary({:ok, preview}, _compiled) do
    "#{preview} matched"
  end

  defp format_target_summary(_preview, compiled) when compiled > 0 do
    "#{compiled} compiled"
  end

  defp format_target_summary(_, _), do: "—"
end
