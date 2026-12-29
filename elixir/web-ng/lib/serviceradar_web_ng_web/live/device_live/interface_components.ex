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
  attr(:interface_metrics_time_range, :string, default: nil)
  attr(:loading, :boolean, default: false)
  attr(:metrics_loading, :boolean, default: false)
  attr(:discovery_job, :any, default: nil)
  attr(:northbound_actions, :list, default: [])
  attr(:northbound_actions_loading, :boolean, default: false)
  attr(:can_launch_northbound, :boolean, default: false)
  attr(:can_edit, :boolean, default: false)
  attr(:can_probe_gnmi, :boolean, default: false)
  attr(:gnmi_context, :map, default: nil)
  attr(:gnmi_probe_loading, :boolean, default: false)
  attr(:gnmi_probe_result, :map, default: nil)
  attr(:gnmi_probe_error, :string, default: nil)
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

    <%!-- gNMI Candidate / Assignment & Capabilities Probe Card --%>
    <.gnmi_telemetry_card
      :if={!@loading}
      device_uid={@device_uid}
      interfaces={@interfaces}
      gnmi_context={@gnmi_context}
      can_probe_gnmi={@can_probe_gnmi}
      gnmi_probe_loading={@gnmi_probe_loading}
      gnmi_probe_result={@gnmi_probe_result}
      gnmi_probe_error={@gnmi_probe_error}
      timezone={@timezone}
    />

    <%!-- Interface Metrics Visualization for Favorited Interfaces --%>
    <InterfaceMetricsSection.interface_metrics_section
      :if={!@loading && @interface_metrics}
      metrics={@interface_metrics}
      time_range={@interface_metrics_time_range}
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

  attr(:device_uid, :string, required: true)
  attr(:interfaces, :list, default: [])
  attr(:gnmi_context, :map, default: nil)
  attr(:can_probe_gnmi, :boolean, default: false)
  attr(:gnmi_probe_loading, :boolean, default: false)
  attr(:gnmi_probe_result, :map, default: nil)
  attr(:gnmi_probe_error, :string, default: nil)
  attr(:timezone, :string, required: true)

  def gnmi_telemetry_card(assigns) do
    candidate = get_in(assigns.gnmi_context || %{}, [:candidate])
    assignment = get_in(assigns.gnmi_context || %{}, [:assignment])
    capabilities = assigns.gnmi_probe_result || (assigns.gnmi_context && assigns.gnmi_context[:capabilities])
    has_caps = is_map(capabilities) and map_size(capabilities) > 0
    streaming = gnmi_streaming_summary(assigns.interfaces)

    assigns =
      assigns
      |> assign(:candidate, candidate)
      |> assign(:assignment, assignment)
      |> assign(:capabilities, capabilities)
      |> assign(:has_caps, has_caps)
      |> assign(:streaming, streaming)

    ~H"""
    <div
      :if={
        @candidate || @assignment || @can_probe_gnmi || @has_caps || @gnmi_probe_error ||
          @streaming.count > 0
      }
      id="device-gnmi-panel"
      class="mb-4 rounded-xl border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex flex-wrap items-center gap-2">
          <.icon name="hero-cpu-chip" class="size-4 text-sr-brand" />
          <span class="text-sm font-semibold">gNMI Streaming Telemetry</span>
          <.ui_badge
            :if={@streaming.count > 0}
            id="gnmi-streaming-live-badge"
            variant="success"
            size="xs"
          >
            Streaming · {@streaming.count} interface(s) · {@streaming.metric_count} metric(s)
          </.ui_badge>
          <.ui_badge
            :if={@candidate}
            id="gnmi-candidate-badge"
            variant="info"
            size="xs"
            title="Detected via passive DPI TLS ALPN h2"
          >
            gNMI Candidate <span :if={@candidate["port"]}> · :{@candidate["port"]}</span>
          </.ui_badge>
          <.ui_badge
            :if={@assignment && !(@assignment.sync_status == :pending && @streaming.count > 0)}
            id="gnmi-assignment-status-badge"
            variant={gnmi_sync_variant(@assignment.sync_status)}
            size="xs"
          >
            {@assignment.sync_status}
          </.ui_badge>
          <span :if={@assignment} class="text-xs font-mono text-sr-muted">
            {@assignment.pool_id} · {@assignment.endpoint}
          </span>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <.link
            :if={@candidate && is_nil(@assignment)}
            navigate={
              ~p"/settings/networks/gnmi/new?device_uid=#{@device_uid}&port=#{@candidate["port"] || 6030}"
            }
          >
            <.ui_button id="gnmi-onboard-candidate-button" type="button" size="xs" variant="outline">
              Configure gNMI Profile
            </.ui_button>
          </.link>
          <.ui_button
            :if={@can_probe_gnmi}
            id="test-gnmi-capabilities-button"
            type="button"
            size="xs"
            variant="primary"
            phx-click="test_gnmi_capabilities"
            disabled={@gnmi_probe_loading}
          >
            <.icon
              name="hero-magnifying-glass-circle"
              class={["size-3.5", @gnmi_probe_loading && "animate-spin"]}
            />
            {if @gnmi_probe_loading, do: "Probing...", else: "Test Capabilities"}
          </.ui_button>
        </div>
      </div>

      <div
        :if={@assignment || @streaming.last_observed_at}
        class="flex flex-wrap items-center gap-4 text-xs text-sr-muted"
      >
        <span :if={@streaming.last_observed_at}>
          Last sample:
          <.user_time
            id={"device-gnmi-sample-#{@device_uid}"}
            value={@streaming.last_observed_at}
            timezone={@timezone}
            style={:compact}
          />
        </span>
        <span :if={@assignment && @assignment.last_puback_at}>
          Last PubAck:
          <.user_time
            id={"device-gnmi-puback-#{@device_uid}"}
            value={@assignment.last_puback_at}
            timezone={@timezone}
            style={:compact}
          />
        </span>
        <span :if={@assignment && @assignment.gap_count > 0} class="text-warning">
          Gaps: {@assignment.gap_count}
        </span>
        <span :if={@assignment && @assignment.redacted_error} class="text-error">
          {@assignment.redacted_error}
        </span>
      </div>

      <div
        :if={@gnmi_probe_error}
        id="gnmi-capabilities-error"
        class="rounded-lg border border-error/30 bg-error/10 px-3 py-2 text-xs text-error"
      >
        {@gnmi_probe_error}
      </div>

      <div
        :if={@has_caps}
        id="gnmi-capabilities-result"
        class="rounded-lg border border-sr-line/70 bg-sr-subtle/30 p-3 space-y-2 text-xs"
      >
        <div class="flex flex-wrap items-center gap-2">
          <.ui_badge
            variant={if(cap_val(@capabilities, :supported) == true, do: "success", else: "error")}
            size="xs"
          >
            {if cap_val(@capabilities, :supported) == true,
              do: "gNMI Supported",
              else: "gNMI Unavailable"}
          </.ui_badge>
          <.ui_badge
            :if={cap_val(@capabilities, :has_proto) == true}
            variant="info"
            size="xs"
          >
            PROTO
          </.ui_badge>
          <.ui_badge
            :if={cap_val(@capabilities, :openconfig_interfaces_supported) == true}
            variant="success"
            size="xs"
          >
            openconfig-interfaces
          </.ui_badge>
          <span :if={cap_val(@capabilities, :gnmi_version)} class="font-mono text-sr-muted">
            v{cap_val(@capabilities, :gnmi_version)}
          </span>
          <span :if={cap_val(@capabilities, :latency_ms)} class="font-mono text-sr-muted">
            {cap_val(@capabilities, :latency_ms)} ms
          </span>
        </div>

        <div
          :if={cap_val(@capabilities, :error_detail)}
          class="text-error font-mono"
        >
          {cap_val(@capabilities, :error_code)}: {cap_val(@capabilities, :error_detail)}
        </div>

        <% models = List.wrap(cap_val(@capabilities, :supported_models)) %>
        <div :if={models != []} class="flex flex-wrap gap-1.5">
          <span
            :for={model <- Enum.take(models, 12)}
            class={[
              "inline-flex items-center rounded border border-sr-line",
              "bg-sr-surface px-1.5 py-0.5 font-mono text-[11px] text-sr-ink"
            ]}
          >
            {model_label(model)}
          </span>
          <span :if={length(models) > 12} class="text-sr-muted">
            +{length(models) - 12} more model(s)
          </span>
        </div>
      </div>
    </div>
    """
  end

  defp gnmi_sync_variant(:synced), do: "success"
  defp gnmi_sync_variant(:failed), do: "error"
  defp gnmi_sync_variant(:pending), do: "warning"
  defp gnmi_sync_variant(_), do: "ghost"

  defp gnmi_streaming_summary(interfaces) when is_list(interfaces) do
    gnmi_ifaces =
      Enum.filter(interfaces, fn iface ->
        is_map(iface) and
          (Map.get(iface, "gnmi_available") == true or
             Map.get(iface, "telemetry_source") in ["gnmi", :gnmi])
      end)

    metric_count =
      gnmi_ifaces
      |> Enum.flat_map(&List.wrap(Map.get(&1, "gnmi_metrics_available")))
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> length()

    last_observed_at =
      gnmi_ifaces
      |> Enum.map(&Map.get(&1, "gnmi_last_observed_at"))
      |> Enum.reject(&is_nil/1)
      |> Enum.sort(:desc)
      |> List.first()

    %{
      count: length(gnmi_ifaces),
      metric_count: metric_count,
      last_observed_at: last_observed_at
    }
  end

  defp gnmi_streaming_summary(_), do: %{count: 0, metric_count: 0, last_observed_at: nil}

  defp cap_val(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp cap_val(_, _), do: nil

  defp model_label(%{} = model) do
    name = model["name"] || model[:name] || "model"
    version = model["version"] || model[:version]
    if is_binary(version) and version != "", do: "#{name}@#{version}", else: name
  end

  defp model_label(model), do: to_string(model)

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
