defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsSection
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceTable

  # ---------------------------------------------------------------------------
  # Interfaces Tab Content (full interfaces list)
  # ---------------------------------------------------------------------------

  attr(:interfaces, :list, required: true)
  attr(:error, :string, default: nil)
  attr(:selected_interfaces, :any, required: true)
  attr(:favorited_interfaces, :any, required: true)
  attr(:device_uid, :string, required: true)
  attr(:timezone, :string, required: true)
  attr(:interface_metrics, :map, default: nil)
  attr(:loading, :boolean, default: false)
  attr(:metrics_loading, :boolean, default: false)
  attr(:discovery_job, :any, default: nil)
  attr(:northbound_actions, :list, default: [])
  attr(:northbound_actions_loading, :boolean, default: false)
  attr(:can_launch_northbound, :boolean, default: false)
  attr(:can_edit, :boolean, default: false)
  attr(:snmp_polling_source, :map, default: nil)
  attr(:interface_metrics_busy, :boolean, default: false)

  def interfaces_tab_content(assigns) do
    selected_count = MapSet.size(assigns.selected_interfaces)

    run_action_disabled? =
      assigns.northbound_actions_loading or assigns.northbound_actions == [] or
        selected_count == 0

    run_action_title =
      cond do
        assigns.northbound_actions_loading ->
          "Checking configured action integrations"

        assigns.northbound_actions == [] ->
          "No launchable interface action integrations are configured"

        selected_count == 0 ->
          "Select at least one interface"

        true ->
          "Run action for selected interfaces"
      end

    assigns =
      assigns
      |> assign(:selected_count, selected_count)
      |> assign(:run_action_disabled?, run_action_disabled?)
      |> assign(:run_action_title, run_action_title)

    ~H"""
    <div :if={@loading} class="rounded-xl border border-sr-line bg-sr-surface p-8 text-center">
      <.ui_spinner size="md" />
      <p class="mt-3 text-sm font-semibold">Loading network interfaces</p>
      <p class="mt-1 text-xs text-sr-muted">
        You can keep using the rest of this device page.
      </p>
    </div>

    <div
      :if={!@loading && @metrics_loading}
      class="mb-4 rounded-xl border border-sr-line bg-sr-surface p-5"
    >
      <div class="flex items-center gap-3 text-sm text-sr-muted">
        <.ui_spinner size="sm" /> Loading favorited interface metrics&hellip;
      </div>
    </div>

    <%!-- Interface Metrics Visualization for Favorited Interfaces --%>
    <InterfaceMetricsSection.interface_metrics_section
      :if={!@loading && @interface_metrics}
      metrics={@interface_metrics}
      can_edit={@can_edit}
      device_uid={@device_uid}
      timezone={@timezone}
      snmp_polling_source={@snmp_polling_source}
      interface_metrics_busy={@interface_metrics_busy}
    />

    <div
      :if={!@loading && inferred_metrics_interfaces?(@interfaces)}
      class="mb-4 rounded-xl border border-sr-line bg-sr-surface px-4 py-3 text-xs text-sr-muted"
    >
      Interfaces listed from SNMP metrics in the last 24 hours. No inventory snapshot was found.
      Check SNMP access and run interface discovery to change their collection.
    </div>

    <%= if !@loading && @interfaces == [] and is_nil(@error) do %>
      <div class="rounded-xl border border-sr-line bg-sr-surface p-6 text-center">
        <.icon name="hero-arrows-right-left" class="size-8 text-sr-ink/30 mx-auto" />
        <p class="text-sm font-semibold text-sr-ink/90 mt-3">
          No interface data yet.
        </p>
        <p class="text-xs text-sr-muted mt-1">
          {empty_interfaces_detail(@discovery_job)}
        </p>
        <div :if={@discovery_job} class="mt-4 inline-flex flex-col gap-2 text-xs">
          <div class="flex flex-wrap items-center justify-center gap-2">
            <span class="font-medium">{@discovery_job.name}</span>
            <.ui_badge variant={mapper_run_status_variant(@discovery_job)} size="xs">
              {mapper_run_status_label(@discovery_job)}
            </.ui_badge>
          </div>
          <div class="text-sr-muted">
            Last run:
            <.user_time
              id={"device-interface-discovery-#{interface_time_key(@discovery_job)}-last-run-at"}
              value={Map.get(@discovery_job, :last_run_at)}
              timezone={@timezone}
              style={:compact}
            />
          </div>
          <div
            :if={is_integer(@discovery_job.last_run_interface_count)}
            class="text-sr-muted"
          >
            Interfaces observed: {@discovery_job.last_run_interface_count}
          </div>
          <div
            :if={is_binary(@discovery_job.last_run_error)}
            class="text-error"
            title={@discovery_job.last_run_error}
          >
            {@discovery_job.last_run_error}
          </div>
          <.link navigate={~p"/settings/networks/discovery/#{@discovery_job.id}/edit"}>
            <.ui_button variant="ghost" size="xs">View discovery job</.ui_button>
          </.link>
        </div>
      </div>
    <% else %>
      <div :if={!@loading} class="rounded-xl border border-sr-line bg-sr-surface">
        <div class="px-4 py-3 border-b border-sr-line">
          <div class="flex items-center justify-between">
            <div class="flex items-center gap-2">
              <.icon name="hero-signal" class="size-4 text-sr-brand" />
              <span class="text-sm font-semibold">Network Interfaces</span>
              <span class="text-xs text-sr-muted">({length(@interfaces)} interfaces)</span>
            </div>
            <%!-- Bulk action toolbar --%>
            <div :if={@selected_count > 0} class="flex items-center gap-2">
              <span class="text-xs text-sr-muted">
                {@selected_count} selected
              </span>
              <.ui_button
                type="button"
                phx-click="clear_interface_selection"
                size="xs"
                variant="ghost"
              >
                Clear
              </.ui_button>
              <.ui_button
                :if={@can_launch_northbound}
                type="button"
                phx-click="run_action_for_interface_selection"
                disabled={@run_action_disabled?}
                title={@run_action_title}
                size="xs"
                variant="primary"
              >
                <.icon name="hero-play" class="size-3" />
                {if @northbound_actions_loading, do: "Checking actions...", else: "Run Action"}
              </.ui_button>
              <.ui_button
                :if={@can_edit}
                type="button"
                phx-click="open_interfaces_bulk_edit"
                size="xs"
                variant="outline"
              >
                <.icon name="hero-pencil-square" class="size-3" /> Bulk Edit
              </.ui_button>
            </div>
          </div>
        </div>
        <div class="p-4">
          <div :if={is_binary(@error)} class="mb-3 flex items-center gap-2 text-xs text-error">
            <span>{@error}</span>
            <.ui_button
              type="button"
              phx-click="switch_tab"
              phx-value-tab="interfaces"
              size="xs"
              variant="outline"
            >
              Retry
            </.ui_button>
          </div>
          <InterfaceTable.table
            interfaces={@interfaces}
            selected_interfaces={@selected_interfaces}
            favorited_interfaces={@favorited_interfaces}
            device_uid={@device_uid}
            timezone={@timezone}
            can_edit={@can_edit}
            interface_metrics_busy={@interface_metrics_busy}
          />
        </div>
      </div>
    <% end %>
    """
  end

  # ---------------------------------------------------------------------------
  # Interfaces Bulk Edit Modal
  # ---------------------------------------------------------------------------

  attr(:form, :any, required: true)
  attr(:selected_count, :integer, required: true)
  attr(:interface_metrics_busy, :boolean, default: false)
  attr(:can_enable_metrics, :boolean, default: true)
  attr(:can_disable_metrics, :boolean, default: true)

  def interfaces_bulk_edit_modal(assigns) do
    ~H"""
    <.ui_modal id="interfaces_bulk_edit_modal" size="sm" on_cancel="close_interfaces_bulk_edit">
      <:title>Bulk Edit Interfaces</:title>

      <p class="text-sm text-sr-muted">
        Apply action to {@selected_count} selected interface(s).
      </p>

      <.form
        for={@form}
        id="interfaces-bulk-form"
        phx-submit="apply_interfaces_bulk_edit"
        class="space-y-4"
      >
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Action</span>
          </label>
          <div class="space-y-2">
            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="favorite"
                class="radio radio-primary radio-sm"
                checked
              />
              <div>
                <div class="flex items-center gap-2">
                  <.icon name="hero-star-solid" class="size-4 text-amber-500" />
                  <span class="font-medium text-sr-ink">Add to Favorites</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Mark selected interfaces as favorites for quick access
                </p>
              </div>
            </label>

            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="unfavorite"
                class="radio radio-primary radio-sm"
              />
              <div>
                <div class="flex items-center gap-2">
                  <.icon name="hero-star" class="size-4 text-sr-muted" />
                  <span class="font-medium text-sr-ink">Remove from Favorites</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Remove selected interfaces from favorites
                </p>
              </div>
            </label>

            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="enable_metrics"
                class="radio radio-primary radio-sm"
                disabled={!@can_enable_metrics}
              />
              <div>
                <div class="flex items-center gap-2">
                  <.icon name="hero-chart-bar-solid" class="size-4 text-emerald-500" />
                  <span class="font-medium text-sr-ink">Enable Metrics Collection</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Enable SNMP polling or show charts for Sysmon interfaces.
                </p>
                <p :if={!@can_enable_metrics} class="mt-1 text-xs text-warning">
                  No SNMP counters were reported for the selection. Check SNMP access and run interface discovery.
                </p>
              </div>
            </label>

            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="disable_metrics"
                class="radio radio-primary radio-sm"
                disabled={!@can_disable_metrics}
              />
              <div>
                <div class="flex items-center gap-2">
                  <.icon name="hero-chart-bar" class="size-4 text-sr-muted" />
                  <span class="font-medium text-sr-ink">Disable Metrics Collection</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Disable SNMP polling or hide charts for Sysmon interfaces.
                </p>
              </div>
            </label>

            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="add_tags"
                class="radio radio-primary radio-sm"
              />
              <div class="flex-1">
                <div class="flex items-center gap-2">
                  <.icon name="hero-tag-solid" class="size-4 text-sr-brand" />
                  <span class="font-medium text-sr-ink">Add Tags</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Add tags to selected interfaces (comma-separated)
                </p>
              </div>
            </label>

            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="mark_internet_egress"
                class="radio radio-primary radio-sm"
              />
              <div>
                <div class="flex items-center gap-2">
                  <.icon name="hero-arrow-up-right" class="size-4 text-sky-500" />
                  <span class="font-medium text-sr-ink">Mark as Internet Egress</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Designate selected interfaces as Internet egress links
                </p>
              </div>
            </label>

            <label class="flex cursor-pointer items-center gap-3 rounded-lg border border-sr-line p-3 hover:bg-sr-subtle/70">
              <input
                type="radio"
                name="bulk[action]"
                value="clear_internet_egress"
                class="radio radio-primary radio-sm"
              />
              <div>
                <div class="flex items-center gap-2">
                  <.icon name="hero-x-circle" class="size-4 text-sr-muted" />
                  <span class="font-medium text-sr-ink">Clear Internet Egress</span>
                </div>
                <p class="mt-1 text-xs text-sr-muted">
                  Remove manual Internet egress designation from selected interfaces
                </p>
              </div>
            </label>
          </div>
        </div>

        <div
          id="tags-input-container"
          class="flex flex-col gap-1.5 hidden"
          phx-hook="BulkEditTagsToggle"
        >
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Tags</span>
          </label>
          <input
            type="text"
            name="bulk[tags]"
            class={ui_field_class()}
            placeholder="Enter tags separated by commas (e.g., wan, critical, primary)"
          />
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">
              Tags will be added to existing tags
            </span>
          </label>
        </div>

        <div class="flex justify-end gap-2 pt-2">
          <.ui_button type="button" phx-click="close_interfaces_bulk_edit" size="sm" variant="ghost">
            Cancel
          </.ui_button>
          <.ui_button
            type="submit"
            size="sm"
            variant="primary"
            phx-disable-with="Saving..."
            disabled={@interface_metrics_busy}
          >
            Apply
          </.ui_button>
        </div>
      </.form>
    </.ui_modal>
    """
  end

  defp inferred_metrics_interfaces?(interfaces) when is_list(interfaces) do
    Enum.any?(interfaces, fn iface ->
      is_map(iface) and Map.get(iface, "inferred_from_metrics") == true
    end)
  end

  defp inferred_metrics_interfaces?(_interfaces), do: false

  defp empty_interfaces_detail(nil) do
    "No interface inventory snapshot was found. If SNMP is polling this device, metrics may still appear once interface indexes are reported."
  end

  defp empty_interfaces_detail(_discovery_job) do
    "Discovery is configured for this device, but no interface observations were returned."
  end

  defp mapper_run_status_label(job) do
    case Map.get(job, :last_run_status) do
      :success -> "Success"
      :error -> "Error"
      _ -> "No runs"
    end
  end

  defp mapper_run_status_variant(job) do
    case Map.get(job, :last_run_status) do
      :success -> "success"
      :error -> "error"
      _ -> "ghost"
    end
  end

  defp interface_time_key(job) do
    (Map.get(job, :id) || Map.get(job, :name) || "latest")
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
    |> String.trim("-")
  end
end
