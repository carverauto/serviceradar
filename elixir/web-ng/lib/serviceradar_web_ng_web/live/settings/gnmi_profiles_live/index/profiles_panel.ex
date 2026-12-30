defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.ProfilesPanel do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets

  attr :profiles, :list, required: true
  attr :assignments, :list, default: []
  attr :assignment_devices, :map, default: %{}
  attr :profile_target_counts, :map, default: %{}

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
                {length(@profiles)} profile(s) · Changes sync automatically to gNMI collectors
              </p>
            </div>
            <div class="flex items-center gap-2">
              <.link navigate={~p"/settings/networks/gnmi/new"}>
                <.ui_button id="gnmi-new-profile-button" variant="primary" size="sm">
                  <.icon name="hero-plus" class="size-4" /> New Profile
                </.ui_button>
              </.link>
            </div>
          </div>
        </:header>

        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "sm", class: "sr-gnmi-profiles-table w-full")}>
            <thead>
              <tr class="text-[0.6875rem] uppercase tracking-wide text-sr-muted">
                <th>Profile</th>
                <th class="w-[168px]">Collector / Transport</th>
                <th class="w-[210px]">Target Query</th>
                <th class="w-[152px]">Targets</th>
                <th class="w-[96px] text-right">Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@profiles == []}>
                <td colspan="5" class="text-center text-sr-muted py-8">
                  No gNMI profiles configured. Create one to start streaming OpenConfig / AI Fabric telemetry.
                </td>
              </tr>
              <%= for profile <- @profiles do %>
                <% target_preview = Map.get(@profile_target_counts, profile.id) %>
                <% compiled_count = Map.get(@assignment_counts, profile.id, 0) %>
                <% status_label = if(profile.enabled, do: "Enabled", else: "Disabled") %>
                <tr class="hover:bg-sr-subtle/40">
                  <td class="min-w-[200px] max-w-[300px]">
                    <div class="flex flex-wrap items-center gap-1.5">
                      <span
                        class={[
                          "size-2 shrink-0 rounded-full",
                          if(profile.enabled, do: "bg-success", else: "bg-sr-muted/35")
                        ]}
                        title={status_label}
                        aria-label={status_label}
                      ></span>
                      <.link
                        navigate={~p"/settings/networks/gnmi/#{profile.id}/edit"}
                        class="font-medium leading-tight hover:text-sr-brand truncate max-w-[200px]"
                        title={profile.name}
                      >
                        {profile.name}
                      </.link>
                      <.ui_badge variant={preset_variant(profile.preset)} size="xs">
                        {MetricsPresets.preset_label(profile.preset)}
                      </.ui_badge>
                      <.ui_badge
                        :if={
                          profile.enabled and is_nil(profile.credential_secret_id) and
                            is_nil(profile.credential_rule_id)
                        }
                        variant="ghost"
                        size="xs"
                        title="Uses rule-based gNMI credential matching if available"
                      >
                        Rule cred
                      </.ui_badge>
                    </div>
                    <p
                      :if={profile.description}
                      class="mt-0.5 pl-3.5 text-xs text-sr-muted truncate max-w-[280px]"
                      title={profile.description}
                    >
                      {profile.description}
                    </p>
                  </td>
                  <td class="max-w-[168px]">
                    <div
                      class="font-mono text-xs text-sr-ink truncate max-w-[152px]"
                      title={profile.pool_id}
                    >
                      {profile.pool_id}
                    </div>
                    <div
                      class="mt-0.5 font-mono text-[11px] text-sr-muted whitespace-nowrap"
                      title={"#{format_mode(profile.connection_mode)} :#{profile.port} · #{profile.sample_interval_seconds}s sample interval"}
                    >
                      {format_mode_compact(profile.connection_mode)} :{profile.port} · {profile.sample_interval_seconds}s
                    </div>
                  </td>
                  <td class="max-w-[210px]">
                    <code
                      class="font-mono text-[11px] bg-sr-subtle/50 px-1.5 py-0.5 rounded truncate block max-w-[196px]"
                      title={profile.target_query}
                    >
                      {profile.target_query}
                    </code>
                  </td>
                  <td class="whitespace-nowrap">
                    <.ui_badge variant="ghost" size="xs">
                      {format_target_summary(target_preview, compiled_count)}
                    </.ui_badge>
                  </td>
                  <td>
                    <div class="flex items-center justify-end gap-0.5">
                      <.link navigate={~p"/settings/networks/gnmi/#{profile.id}/edit"}>
                        <.ui_button
                          variant="ghost"
                          size="xs"
                          square
                          title="Edit profile"
                          aria-label={"Edit #{profile.name}"}
                        >
                          <.icon name="hero-pencil" class="size-3.5" />
                        </.ui_button>
                      </.link>
                      <.ui_button
                        variant="ghost"
                        size="xs"
                        square
                        phx-click="toggle_profile"
                        phx-value-id={profile.id}
                        title={if profile.enabled, do: "Disable profile", else: "Enable profile"}
                        aria-label={
                          if profile.enabled,
                            do: "Disable #{profile.name}",
                            else: "Enable #{profile.name}"
                        }
                      >
                        <.icon
                          name={if profile.enabled, do: "hero-pause-circle", else: "hero-play-circle"}
                          class="size-3.5"
                        />
                      </.ui_button>
                      <.ui_button
                        variant="ghost"
                        size="xs"
                        square
                        phx-click="delete_profile"
                        phx-value-id={profile.id}
                        data-confirm="Delete this gNMI profile?"
                        title="Delete profile"
                        aria-label={"Delete #{profile.name}"}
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

      <.ui_panel :if={@assignments != []}>
        <:header>
          <div class="flex items-center justify-between w-full">
            <div>
              <div class="text-sm font-semibold">Compiled Target Assignments</div>
              <p class="text-xs text-sr-muted">
                {assignment_summary_text(@assignments)}
              </p>
            </div>
          </div>
        </:header>

        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "xs", class: "sr-gnmi-assignments-table w-full")}>
            <thead>
              <tr class="text-[0.6875rem] uppercase tracking-wide text-sr-muted">
                <th>Device</th>
                <th class="w-[168px]">Endpoint</th>
                <th class="w-[180px]">Pool / Mode</th>
                <th class="w-[160px]">Sync</th>
                <th class="w-[64px] text-right">Gaps</th>
              </tr>
            </thead>
            <tbody>
              <%= for assignment <- @assignments do %>
                <% {device_label, show_uid?} =
                  device_display(assignment.device_uid, @assignment_devices) %>
                <% source_badge = assignment_source_badge(assignment) %>
                <tr class="hover:bg-sr-subtle/40">
                  <td class="min-w-[180px] max-w-[260px]">
                    <div class="flex items-center gap-1.5 min-w-0">
                      <.link
                        navigate={~p"/devices/#{assignment.device_uid}"}
                        class="font-medium text-xs text-sr-brand hover:underline truncate max-w-[180px]"
                        title={device_label}
                      >
                        {device_label}
                      </.link>
                      <.ui_badge
                        variant={source_badge.variant}
                        size="xs"
                        class="shrink-0"
                        data-testid={"assignment-source-#{source_badge.kind}"}
                        title={source_badge.title}
                      >
                        {source_badge.label}
                      </.ui_badge>
                    </div>
                    <div
                      :if={show_uid?}
                      class="font-mono text-[10px] text-sr-muted truncate max-w-[244px]"
                      title={assignment.device_uid}
                    >
                      {assignment.device_uid}
                    </div>
                  </td>
                  <td class="font-mono text-xs whitespace-nowrap">{assignment.endpoint}</td>
                  <td class="max-w-[180px]">
                    <div
                      class="font-mono text-xs truncate max-w-[164px]"
                      title={"#{assignment.pool_id} · block #{assignment.block_id}"}
                    >
                      {assignment.pool_id} · b{String.pad_leading(
                        Integer.to_string(assignment.block_id),
                        3,
                        "0"
                      )}
                    </div>
                    <div
                      class="font-mono text-[11px] text-sr-muted whitespace-nowrap"
                      title={format_mode(assignment.connection_mode)}
                    >
                      {format_mode_compact(assignment.connection_mode)}
                    </div>
                  </td>
                  <td class="max-w-[180px]">
                    <.ui_badge variant={sync_variant(assignment.sync_status)} size="xs">
                      {assignment.sync_status}
                    </.ui_badge>
                    <p
                      :if={assignment.redacted_error}
                      class="text-[11px] text-error mt-0.5 truncate max-w-[168px]"
                      title={assignment.redacted_error}
                    >
                      {assignment.redacted_error}
                    </p>
                  </td>
                  <td class="font-mono text-xs text-right">{assignment.gap_count}</td>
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

  defp format_mode_compact(:dial_out_grpctunnel), do: "dial-out"
  defp format_mode_compact(:dial_in), do: "dial-in"
  defp format_mode_compact(mode), do: to_string(mode)

  defp device_display(device_uid, assignment_devices) do
    device = Map.get(assignment_devices, device_uid)

    primary =
      (device && (non_blank(Map.get(device, :hostname)) || non_blank(Map.get(device, :ip)))) ||
        device_uid

    {primary, primary != device_uid}
  end

  defp assignment_source_badge(assignment) do
    override_id = Map.get(assignment, :override_id)
    profile_id = Map.get(assignment, :profile_id)

    cond do
      is_binary(override_id) and override_id != "" and is_nil(profile_id) ->
        %{
          kind: "standalone",
          label: "Standalone",
          variant: "info",
          title: "Standalone per-device gNMI override"
        }

      is_binary(override_id) and override_id != "" ->
        %{
          kind: "override",
          label: "Override",
          variant: "warning",
          title: "Per-device override layered on fleet profile"
        }

      true ->
        %{
          kind: "profile",
          label: "Profile",
          variant: "ghost",
          title: "Compiled from fleet gNMI profile"
        }
    end
  end

  defp assignment_summary_text(assignments) do
    total = length(assignments)

    active =
      Enum.count(assignments, fn assignment ->
        Map.get(assignment, :enabled, true) != false and Map.get(assignment, :sync_status) != :disabled
      end)

    if active == total do
      "#{active} active target assignment(s)"
    else
      "#{active} active of #{total} target assignment(s)"
    end
  end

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

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_), do: nil
end
