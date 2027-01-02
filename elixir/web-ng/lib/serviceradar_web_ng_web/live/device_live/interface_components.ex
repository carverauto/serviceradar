defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsSection
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceTable
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery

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
  attr(:can_manage_gnmi, :boolean, default: false)
  attr(:gnmi_context, :map, default: nil)
  attr(:gnmi_editor_open, :boolean, default: false)
  attr(:gnmi_override_form, :any, default: nil)
  attr(:gnmi_credentials, :list, default: [])
  attr(:gnmi_rules, :list, default: [])
  attr(:gnmi_known_pools, :list, default: ["pool-core-01"])
  attr(:gnmi_probe_loading, :boolean, default: false)
  attr(:gnmi_probe_result, :map, default: nil)
  attr(:gnmi_probe_error, :string, default: nil)
  attr(:snmp_polling_source, :map, default: nil)
  attr(:interface_metrics_busy, :boolean, default: false)
  attr(:lag_members_by_interface, :map, default: %{})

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

    <%!-- gNMI Candidate / Override / Assignment & Capabilities Probe Card --%>
    <.gnmi_telemetry_card
      :if={!@loading}
      device_uid={@device_uid}
      gnmi_context={@gnmi_context}
      can_probe_gnmi={@can_probe_gnmi}
      can_manage_gnmi={@can_manage_gnmi}
      gnmi_editor_open={@gnmi_editor_open}
      gnmi_override_form={@gnmi_override_form}
      gnmi_credentials={@gnmi_credentials}
      gnmi_rules={@gnmi_rules}
      gnmi_known_pools={@gnmi_known_pools}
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
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="flex flex-wrap items-center gap-2">
              <.icon name="hero-signal" class="size-4 text-sr-brand" />
              <span class="text-sm font-semibold">Network Interfaces</span>
              <span class="text-xs text-sr-muted">({length(@interfaces)} interfaces)</span>
              <% gnmi_scope_mode = get_in(@gnmi_context || %{}, [:interface_scope_mode]) || :all %>
              <.ui_badge
                :if={Enum.any?(@interfaces, &MetricsQuery.gnmi?/1)}
                id="gnmi-interface-scope-badge"
                variant={if(gnmi_scope_mode == :selected, do: "warning", else: "ghost")}
                size="xs"
                title={
                  if(gnmi_scope_mode == :selected,
                    do:
                      "Collector subscribes only to explicitly enabled gNMI interfaces and counters",
                    else: "Collector subscribes to all interfaces using wildcard OpenConfig paths"
                  )
                }
              >
                gNMI scope: {if(gnmi_scope_mode == :selected, do: "Selected", else: "All")}
              </.ui_badge>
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
            lag_members_by_interface={@lag_members_by_interface}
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
                  Enable SNMP polling, gNMI interface collection, or show charts for Sysmon interfaces.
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
                  Disable SNMP polling, gNMI interface collection, or hide charts for Sysmon interfaces.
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
  attr(:gnmi_context, :map, default: nil)
  attr(:can_probe_gnmi, :boolean, default: false)
  attr(:can_manage_gnmi, :boolean, default: false)
  attr(:gnmi_editor_open, :boolean, default: false)
  attr(:gnmi_override_form, :any, default: nil)
  attr(:gnmi_credentials, :list, default: [])
  attr(:gnmi_rules, :list, default: [])
  attr(:gnmi_known_pools, :list, default: ["pool-core-01"])
  attr(:gnmi_probe_loading, :boolean, default: false)
  attr(:gnmi_probe_result, :map, default: nil)
  attr(:gnmi_probe_error, :string, default: nil)
  attr(:timezone, :string, required: true)

  def gnmi_telemetry_card(assigns) do
    ctx = assigns.gnmi_context || %{}
    candidate = get_in(ctx, [:candidate])
    assignment = get_in(ctx, [:assignment])
    override = get_in(ctx, [:override])
    matched_profile = get_in(ctx, [:matched_profile])
    suggestions = List.wrap(get_in(ctx, [:capability_suggestions]))
    scope_mode = get_in(ctx, [:interface_scope_mode]) || (override && override.interface_scope_mode) || :all
    capabilities = assigns.gnmi_probe_result || ctx[:capabilities]
    has_caps = is_map(capabilities) and map_size(capabilities) > 0
    paused? = not is_nil(override) and Map.get(override, :enabled, true) == false
    configured? = not is_nil(override) or not is_nil(matched_profile) or not is_nil(assignment)

    show_panel? =
      not is_nil(candidate) or not is_nil(assignment) or not is_nil(override) or
        not is_nil(matched_profile) or has_caps or not is_nil(assigns.gnmi_probe_error) or
        assigns.gnmi_editor_open or assigns.can_manage_gnmi

    form =
      assigns.gnmi_override_form ||
        to_form(default_gnmi_override_form_params(override, matched_profile, candidate, assignment),
          as: :gnmi_override
        )

    assigns =
      assigns
      |> assign(:candidate, candidate)
      |> assign(:assignment, assignment)
      |> assign(:override, override)
      |> assign(:matched_profile, matched_profile)
      |> assign(:suggestions, suggestions)
      |> assign(:scope_mode, scope_mode)
      |> assign(:capabilities, capabilities)
      |> assign(:has_caps, has_caps)
      |> assign(:paused?, paused?)
      |> assign(:configured?, configured?)
      |> assign(:show_panel?, show_panel?)
      |> assign(:override_form, form)

    ~H"""
    <div
      :if={@show_panel?}
      id="device-gnmi-panel"
      class="mb-4 rounded-xl border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex flex-wrap items-center gap-2 min-w-0">
          <.icon name="hero-cpu-chip" class="size-4 text-sr-brand shrink-0" />
          <span class="text-sm font-semibold">gNMI Streaming Telemetry</span>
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
            :if={@matched_profile}
            id="gnmi-inherited-profile-badge"
            variant="ghost"
            size="xs"
            title="Base configuration inherited from fleet gNMI profile"
          >
            From profile: {@matched_profile.name}
          </.ui_badge>
          <.ui_badge
            :if={@override}
            id="gnmi-override-source-badge"
            variant={if(@matched_profile, do: "warning", else: "info")}
            size="xs"
          >
            {if @matched_profile, do: "Override", else: "Standalone"}
          </.ui_badge>
          <.ui_badge
            :if={@paused?}
            id="gnmi-paused-badge"
            variant="warning"
            size="xs"
          >
            Paused
          </.ui_badge>
          <.ui_badge
            :if={@configured?}
            id="gnmi-scope-mode-badge"
            variant={if(@scope_mode == :selected, do: "warning", else: "ghost")}
            size="xs"
          >
            Interfaces: {if(@scope_mode == :selected, do: "Selected", else: "All")}
          </.ui_badge>
          <.ui_badge
            :if={@assignment}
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
          <.ui_button
            :if={@can_manage_gnmi && !@configured? && !@gnmi_editor_open}
            id="gnmi-enable-device-button"
            type="button"
            size="xs"
            variant="primary"
            phx-click="toggle_gnmi_editor"
          >
            <.icon name="hero-plus" class="size-3.5" /> Enable gNMI
          </.ui_button>
          <.ui_button
            :if={@can_manage_gnmi && (@configured? || @gnmi_editor_open)}
            id="gnmi-toggle-editor-button"
            type="button"
            size="xs"
            variant="outline"
            phx-click="toggle_gnmi_editor"
          >
            <.icon name="hero-adjustments-horizontal" class="size-3.5" />
            {if @gnmi_editor_open, do: "Close Settings", else: "Configure"}
          </.ui_button>
          <.ui_button
            :if={@can_manage_gnmi && @configured?}
            id="gnmi-pause-resume-button"
            type="button"
            size="xs"
            variant="ghost"
            phx-click="toggle_gnmi_pause"
          >
            <.icon
              name={if @paused?, do: "hero-play-circle", else: "hero-pause-circle"}
              class="size-3.5"
            />
            {if @paused?, do: "Resume", else: "Pause"}
          </.ui_button>
          <.ui_button
            :if={@can_manage_gnmi && @override}
            id="gnmi-revert-override-button"
            type="button"
            size="xs"
            variant="ghost"
            phx-click="delete_gnmi_override"
            data-confirm={
              if @matched_profile,
                do: "Revert this device to fleet profile defaults?",
                else: "Remove standalone gNMI configuration from this device?"
            }
          >
            <.icon name="hero-arrow-uturn-left" class="size-3.5" />
            {if @matched_profile, do: "Revert to Profile", else: "Remove"}
          </.ui_button>
          <.link
            :if={@candidate && is_nil(@assignment) && !@can_manage_gnmi}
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
            variant={if(@can_manage_gnmi && !@configured?, do: "outline", else: "primary")}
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

      <div :if={@assignment} class="flex flex-wrap items-center gap-4 text-xs text-sr-muted">
        <span :if={@assignment.last_puback_at}>
          Last PubAck:
          <.user_time
            id={"device-gnmi-puback-#{@device_uid}"}
            value={@assignment.last_puback_at}
            timezone={@timezone}
            style={:compact}
          />
        </span>
        <span :if={@assignment.gap_count > 0} class="text-warning">
          Gaps: {@assignment.gap_count}
        </span>
        <span :if={@assignment.redacted_error} class="text-error">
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

      <.form
        :if={@can_manage_gnmi && @gnmi_editor_open}
        for={@override_form}
        id="gnmi-override-form"
        phx-change="validate_gnmi_override"
        phx-submit="save_gnmi_override"
        class="rounded-lg border border-sr-line bg-sr-subtle/20 p-4 space-y-4"
      >
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div>
            <div class="text-xs font-semibold text-sr-ink">
              {if @matched_profile,
                do: "Device Override (layers on #{@matched_profile.name})",
                else: "Standalone gNMI Collection"}
            </div>
            <p class="text-[11px] text-sr-muted">
              Credentials stay in unified custody (Settings -> Networks -> Credentials).
            </p>
          </div>
          <label class="inline-flex items-center gap-2 text-xs text-sr-ink cursor-pointer">
            <input type="hidden" name="gnmi_override[enabled]" value="false" />
            <input
              type="checkbox"
              name="gnmi_override[enabled]"
              value="true"
              checked={to_string(@override_form[:enabled].value) != "false"}
              class={ui_toggle_class(size: "sm")}
            />
            <span>Enabled</span>
          </label>
        </div>

        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3">
          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-pool">
              Collector Pool
            </label>
            <input
              id="gnmi-override-pool"
              type="text"
              name="gnmi_override[pool_id]"
              list="gnmi-known-pools-list"
              value={@override_form[:pool_id].value}
              placeholder={(@matched_profile && @matched_profile.pool_id) || "pool-core-01"}
              class={ui_field_class(size: "sm", mono: true)}
            />
            <datalist id="gnmi-known-pools-list">
              <option :for={pool <- @gnmi_known_pools} value={pool} />
            </datalist>
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-port">
              Port
            </label>
            <input
              id="gnmi-override-port"
              type="number"
              min="1"
              max="65535"
              name="gnmi_override[port]"
              value={@override_form[:port].value}
              placeholder={to_string((@matched_profile && @matched_profile.port) || 6030)}
              class={ui_field_class(size: "sm", mono: true)}
            />
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-connection-mode">
              Connection Mode
            </label>
            <select
              id="gnmi-override-connection-mode"
              name="gnmi_override[connection_mode]"
              class={ui_field_class(size: "sm")}
            >
              <option value="" selected={blank_val?(@override_form[:connection_mode].value)}>
                {if @matched_profile,
                  do: "Inherit (#{@matched_profile.connection_mode})",
                  else: "dial_in"}
              </option>
              <option
                value="dial_in"
                selected={to_string(@override_form[:connection_mode].value) == "dial_in"}
              >
                Dial-in
              </option>
              <option
                value="dial_out_grpctunnel"
                selected={to_string(@override_form[:connection_mode].value) == "dial_out_grpctunnel"}
              >
                Dial-out (grpctunnel)
              </option>
            </select>
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-tls-mode">
              TLS Mode
            </label>
            <select
              id="gnmi-override-tls-mode"
              name="gnmi_override[tls_mode]"
              class={ui_field_class(size: "sm")}
            >
              <option value="" selected={blank_val?(@override_form[:tls_mode].value)}>
                {if @matched_profile,
                  do: "Inherit (#{@matched_profile.tls_mode})",
                  else: "verified_tls"}
              </option>
              <option
                value="verified_tls"
                selected={to_string(@override_form[:tls_mode].value) == "verified_tls"}
              >
                Verified TLS
              </option>
              <option value="mtls" selected={to_string(@override_form[:tls_mode].value) == "mtls"}>
                mTLS
              </option>
              <option
                value="skip_verify"
                selected={to_string(@override_form[:tls_mode].value) == "skip_verify"}
              >
                Skip Verify
              </option>
            </select>
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-preset">
              Preset
            </label>
            <select
              id="gnmi-override-preset"
              name="gnmi_override[preset]"
              class={ui_field_class(size: "sm")}
            >
              <option value="" selected={blank_val?(@override_form[:preset].value)}>
                {if @matched_profile,
                  do: "Inherit (#{@matched_profile.preset})",
                  else: "standard_interface"}
              </option>
              <option
                value="standard_interface"
                selected={to_string(@override_form[:preset].value) == "standard_interface"}
              >
                Standard Interface
              </option>
              <option
                value="spectrum_x_roce"
                selected={to_string(@override_form[:preset].value) == "spectrum_x_roce"}
              >
                Spectrum-X RoCEv2
              </option>
              <option
                value="arista_sonic_optics"
                selected={to_string(@override_form[:preset].value) == "arista_sonic_optics"}
              >
                Arista / SONiC Optics
              </option>
              <option
                value="routing_control_plane"
                selected={to_string(@override_form[:preset].value) == "routing_control_plane"}
              >
                Routing Control Plane
              </option>
              <option value="custom" selected={to_string(@override_form[:preset].value) == "custom"}>
                Custom
              </option>
            </select>
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-sample-interval">
              Sample Interval (s)
            </label>
            <input
              id="gnmi-override-sample-interval"
              type="number"
              min="1"
              max="3600"
              name="gnmi_override[sample_interval_seconds]"
              value={@override_form[:sample_interval_seconds].value}
              placeholder={
                to_string((@matched_profile && @matched_profile.sample_interval_seconds) || 10)
              }
              class={ui_field_class(size: "sm", mono: true)}
            />
          </div>

          <div class="flex flex-col gap-1">
            <label
              class="text-[11px] font-medium text-sr-muted"
              for="gnmi-override-heartbeat-interval"
            >
              Heartbeat (s)
            </label>
            <input
              id="gnmi-override-heartbeat-interval"
              type="number"
              min="1"
              max="86400"
              name="gnmi_override[heartbeat_interval_seconds]"
              value={@override_form[:heartbeat_interval_seconds].value}
              placeholder={
                to_string((@matched_profile && @matched_profile.heartbeat_interval_seconds) || 60)
              }
              class={ui_field_class(size: "sm", mono: true)}
            />
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-scope-mode">
              Interface Scope
            </label>
            <select
              id="gnmi-override-scope-mode"
              name="gnmi_override[interface_scope_mode]"
              class={ui_field_class(size: "sm")}
            >
              <option
                value="all"
                selected={to_string(@override_form[:interface_scope_mode].value) != "selected"}
              >
                All interfaces (wildcard)
              </option>
              <option
                value="selected"
                selected={to_string(@override_form[:interface_scope_mode].value) == "selected"}
              >
                Selected interfaces only
              </option>
            </select>
          </div>

          <div class="flex flex-col gap-1 sm:col-span-2">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-credential-secret">
              Credential Secret Reference
            </label>
            <select
              id="gnmi-override-credential-secret"
              name="gnmi_override[credential_secret_id]"
              class={ui_field_class(size: "sm")}
            >
              <option value="" selected={blank_val?(@override_form[:credential_secret_id].value)}>
                Inherit / Match credential rules
              </option>
              <option
                :for={secret <- @gnmi_credentials}
                value={secret.id}
                selected={
                  to_string(@override_form[:credential_secret_id].value) == to_string(secret.id)
                }
              >
                {secret.name}
              </option>
            </select>
          </div>

          <div class="flex flex-col gap-1 sm:col-span-2">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-credential-rule">
              Credential Rule Reference
            </label>
            <select
              id="gnmi-override-credential-rule"
              name="gnmi_override[credential_rule_id]"
              class={ui_field_class(size: "sm")}
            >
              <option value="" selected={blank_val?(@override_form[:credential_rule_id].value)}>
                None / Auto-match
              </option>
              <option
                :for={rule <- @gnmi_rules}
                value={rule.id}
                selected={to_string(@override_form[:credential_rule_id].value) == to_string(rule.id)}
              >
                {rule.name}
              </option>
            </select>
          </div>
        </div>

        <div :if={@suggestions != []} id="gnmi-capability-suggestions" class="space-y-1.5">
          <div class="text-[11px] font-medium text-sr-muted">
            Capability Quick-Picks (click to add)
          </div>
          <div class="flex flex-wrap gap-1.5">
            <.ui_button
              :for={suggestion <- @suggestions}
              id={"gnmi-suggestion-#{suggestion.id}"}
              type="button"
              size="xs"
              variant="outline"
              phx-click="add_gnmi_suggestion"
              phx-value-id={suggestion.id}
              title={suggestion.description}
            >
              <.icon name="hero-plus" class="size-3" /> {suggestion.label}
            </.ui_button>
          </div>
        </div>

        <div class="grid grid-cols-1 lg:grid-cols-2 gap-3">
          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-extra-subs">
              Extra Subscriptions (JSON array)
            </label>
            <textarea
              id="gnmi-override-extra-subs"
              name="gnmi_override[extra_subscriptions_json]"
              rows="3"
              class={ui_field_class(size: "sm", mono: true, class: "text-[11px]")}
            >{@override_form[:extra_subscriptions_json].value}</textarea>
          </div>

          <div class="flex flex-col gap-1">
            <label class="text-[11px] font-medium text-sr-muted" for="gnmi-override-extra-mappings">
              Extra Metric Mappings (JSON array)
            </label>
            <textarea
              id="gnmi-override-extra-mappings"
              name="gnmi_override[extra_metric_mappings_json]"
              rows="3"
              class={ui_field_class(size: "sm", mono: true, class: "text-[11px]")}
            >{@override_form[:extra_metric_mappings_json].value}</textarea>
          </div>
        </div>

        <div class="flex items-center justify-end gap-2 pt-1">
          <.ui_button type="button" size="xs" variant="ghost" phx-click="toggle_gnmi_editor">
            Cancel
          </.ui_button>
          <.ui_button id="gnmi-override-save-button" type="submit" size="xs" variant="primary">
            <.icon name="hero-check" class="size-3.5" /> Save & Sync
          </.ui_button>
        </div>
      </.form>
    </div>
    """
  end

  defp default_gnmi_override_form_params(override, matched_profile, candidate, assignment) do
    %{
      "enabled" => if(override, do: override.enabled != false, else: true),
      "pool_id" =>
        (override && override.pool_id) ||
          (assignment && assignment.pool_id) ||
          if(is_nil(matched_profile), do: "pool-core-01", else: ""),
      "port" =>
        (override && override.port) ||
          (is_nil(matched_profile) && candidate && candidate["port"]) ||
          "",
      "connection_mode" => (override && override.connection_mode && to_string(override.connection_mode)) || "",
      "tls_mode" => (override && override.tls_mode && to_string(override.tls_mode)) || "",
      "preset" => (override && override.preset && to_string(override.preset)) || "",
      "sample_interval_seconds" => (override && override.sample_interval_seconds) || "",
      "heartbeat_interval_seconds" => (override && override.heartbeat_interval_seconds) || "",
      "interface_scope_mode" =>
        (override && override.interface_scope_mode && to_string(override.interface_scope_mode)) || "all",
      "credential_secret_id" => (override && override.credential_secret_id) || "",
      "credential_rule_id" => (override && override.credential_rule_id) || "",
      "extra_subscriptions_json" => Jason.encode!((override && override.extra_subscriptions) || [], pretty: true),
      "extra_metric_mappings_json" => Jason.encode!((override && override.extra_metric_mappings) || [], pretty: true)
    }
  end

  defp blank_val?(nil), do: true
  defp blank_val?(""), do: true
  defp blank_val?(_), do: false

  defp gnmi_sync_variant(:synced), do: "success"
  defp gnmi_sync_variant(:failed), do: "error"
  defp gnmi_sync_variant(:pending), do: "warning"
  defp gnmi_sync_variant(_), do: "ghost"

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
