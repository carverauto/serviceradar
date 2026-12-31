defmodule ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.Panels do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  # Profiles Panel
  attr :profiles, :list, required: true
  attr :json_preview, :any, default: nil

  def profiles_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center justify-between w-full">
          <div>
            <div class="text-sm font-semibold">Host Health Profiles</div>
            <p class="text-xs text-sr-muted">
              {length(@profiles)} profile(s) configured
            </p>
          </div>
          <.link navigate={~p"/settings/sysmon/new"}>
            <.ui_button variant="primary" size="sm">
              <.icon name="hero-plus" class="size-4" /> New Profile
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
              <th>Targeting</th>
              <th>Interval</th>
              <th>Collectors</th>
              <th>Actions</th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@profiles == []}>
              <td colspan="6" class="text-center text-sr-muted py-8">
                No sysmon profiles configured. Create one to start monitoring systems.
              </td>
            </tr>
            <%= for profile <- @profiles do %>
              <tr class="hover:bg-sr-subtle/40">
                <td>
                  <button
                    phx-click="toggle_profile"
                    phx-value-id={profile.id}
                    class="flex items-center gap-1.5 cursor-pointer"
                  >
                    <span class={"size-2 rounded-full #{if profile.enabled, do: "bg-success", else: "bg-sr-muted/30"}"}></span>
                    <span class="text-xs">{if profile.enabled, do: "Enabled", else: "Disabled"}</span>
                  </button>
                </td>
                <td>
                  <div class="flex items-center gap-2">
                    <.link
                      navigate={~p"/settings/sysmon/#{profile.id}/edit"}
                      class="font-medium hover:text-sr-brand"
                    >
                      {profile.name}
                    </.link>
                  </div>
                  <p :if={profile.description} class="text-xs text-sr-muted truncate max-w-xs">
                    {profile.description}
                  </p>
                </td>
                <td class="text-xs max-w-xs">
                  <%= if profile.target_query && profile.target_query != "" do %>
                    <code
                      class="font-mono text-[11px] bg-sr-subtle/50 px-1.5 py-0.5 rounded truncate block max-w-[200px]"
                      title={profile.target_query}
                    >
                      {profile.target_query}
                    </code>
                  <% else %>
                    <span class="text-sr-muted">No targeting (will not match devices)</span>
                  <% end %>
                </td>
                <td class="font-mono text-xs">
                  {profile.sample_interval}
                </td>
                <td>
                  <div class="flex flex-wrap gap-1">
                    <.ui_badge :if={profile.collect_cpu} variant="ghost" size="xs">CPU</.ui_badge>
                    <.ui_badge :if={profile.collect_memory} variant="ghost" size="xs">
                      Memory
                    </.ui_badge>
                    <.ui_badge :if={profile.collect_disk} variant="ghost" size="xs">Disk</.ui_badge>
                    <.ui_badge :if={profile.collect_network} variant="ghost" size="xs">
                      Network
                    </.ui_badge>
                    <.ui_badge :if={profile.collect_processes} variant="ghost" size="xs">
                      Processes
                    </.ui_badge>
                    <.ui_badge :if={profile.collect_processes} variant="ghost" size="xs">
                      {process_limit_label(profile.process_limit)}
                    </.ui_badge>
                    <.ui_badge :if={profile.collect_cgroups} variant="ghost" size="xs">
                      Workloads
                    </.ui_badge>
                  </div>
                </td>
                <td>
                  <div class="flex items-center gap-1">
                    <.ui_button
                      variant="ghost"
                      size="xs"
                      phx-click="preview_json"
                      phx-value-id={profile.id}
                      title="Preview JSON config"
                    >
                      <.icon name="hero-code-bracket" class="size-3" />
                    </.ui_button>
                    <.link navigate={~p"/settings/sysmon/#{profile.id}/edit"}>
                      <.ui_button variant="ghost" size="xs" title="Edit profile">
                        <.icon name="hero-pencil" class="size-3" />
                      </.ui_button>
                    </.link>
                    <.ui_button
                      variant="ghost"
                      size="xs"
                      phx-click="delete_profile"
                      phx-value-id={profile.id}
                      data-confirm="Are you sure you want to delete this profile?"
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
    """
  end

  # JSON Preview Modal
  attr :json_preview, :string, required: true

  def json_preview_modal(assigns) do
    ~H"""
    <.ui_modal id="sysmon-json-preview-modal" on_cancel="close_preview">
      <:title>Compiled Config Preview</:title>
      <pre class="max-h-96 overflow-x-auto rounded-lg border border-sr-line bg-sr-subtle/60 p-4 font-mono text-xs text-sr-ink">{@json_preview}</pre>
      <:actions>
        <.ui_button phx-click="close_preview" size="sm" variant="neutral">Close</.ui_button>
      </:actions>
    </.ui_modal>
    """
  end

  defp process_limit_label(limit) when is_integer(limit) and limit > 0, do: "Top #{limit}"
  defp process_limit_label(_limit), do: "All processes"
end
