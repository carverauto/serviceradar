defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.ProfileForm do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.QueryBuilderComponents

  alias ServiceRadarWebNG.Gnmi
  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  attr :form, :any, required: true
  attr :show_form, :atom, required: true
  attr :selected_profile, :any, default: nil
  attr :selected_metric_keys, :list, default: []
  attr :subscriptions, :list, default: []
  attr :metric_mappings, :list, default: []
  attr :custom_subscriptions_json, :string, default: "[]"
  attr :custom_mappings_json, :string, default: "[]"
  attr :target_preview, :map, default: %{count: 0, sample: []}
  attr :builder_open, :boolean, default: false
  attr :builder, :map, default: %{}
  attr :builder_sync, :boolean, default: true
  attr :gnmi_credentials, :list, default: []
  attr :gnmi_rules, :list, default: []
  attr :known_pools, :list, default: ["pool-core-01"]

  def profile_form(assigns) do
    config = Catalog.entity("devices")
    preset_value = to_string(assigns.form[:preset].value || "standard_interface")
    connection_mode = to_string(assigns.form[:connection_mode].value || "dial_in")
    current_port = to_string(assigns.form[:port].value || "6030")

    credential_options =
      [{"Resolve via Credential Rules (recommended)", ""}] ++
        Enum.map(assigns.gnmi_credentials, fn secret ->
          {"#{secret.name} (#{secret.username || secret.credential_kind})", secret.id}
        end)

    rule_options =
      [{"Match automatically by device / pool / partition", ""}] ++
        Enum.map(assigns.gnmi_rules, fn rule ->
          {"#{rule.name} (#{rule.scope_type}: #{rule.scope_value})", rule.id}
        end)

    assigns =
      assigns
      |> assign(:config, config)
      |> assign(:preset_value, preset_value)
      |> assign(:connection_mode, connection_mode)
      |> assign(:current_port, current_port)
      |> assign(:credential_options, credential_options)
      |> assign(:rule_options, rule_options)
      |> assign(:standard_ports, Gnmi.standard_ports())
      |> assign(:preset_options, MetricsPresets.preset_options())
      |> assign(:metric_groups, MetricsPresets.metric_groups())

    ~H"""
    <.ui_panel>
      <:header>
        <div class="flex items-center justify-between w-full">
          <div class="text-sm font-semibold">
            {if @show_form == :new_profile,
              do: "New gNMI Profile",
              else: "Edit #{@selected_profile.name}"}
          </div>
          <.link
            navigate={~p"/settings/networks/credentials?provider=gnmi"}
            class="text-xs text-sr-brand hover:underline"
          >
            Step 1: Manage gNMI Credentials &rarr;
          </.link>
        </div>
      </:header>

      <.form
        for={@form}
        id="gnmi-profile-form"
        phx-submit="save_profile"
        phx-change="validate_profile"
        phx-debounce="250"
        class="space-y-6"
      >
        <%!-- Basic Information --%>
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Profile &amp; Pool
          </h3>

          <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
            <div class="md:col-span-2">
              <.input
                type="text"
                field={@form[:name]}
                label="Profile Name"
                class={ui_field_class(class: "w-full")}
                placeholder="e.g., AI Fabric Leaf Switches"
                required
              />
            </div>
            <div>
              <.input
                type="number"
                field={@form[:priority]}
                label="Priority"
                class={ui_field_class(class: "w-full")}
                min="0"
              />
            </div>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
            <div>
              <.input
                type="text"
                field={@form[:pool_id]}
                label="Collector Pool ID"
                class={ui_field_class(mono: true, class: "w-full")}
                list="gnmi-known-pools"
                placeholder="pool-core-01"
                required
              />
              <datalist id="gnmi-known-pools">
                <option :for={pool <- @known_pools} value={pool}>{pool}</option>
              </datalist>
            </div>
            <div>
              <.input
                type="text"
                field={@form[:partition_id]}
                label="Partition ID"
                class={ui_field_class(mono: true, class: "w-full")}
                placeholder="default"
                required
              />
            </div>
            <div class="flex items-end pb-2">
              <.input
                type="checkbox"
                field={@form[:enabled]}
                label="Enable profile"
              />
            </div>
          </div>

          <.input
            type="textarea"
            field={@form[:description]}
            label="Description"
            class={ui_field_class(class: "w-full min-h-20 py-2")}
            placeholder="Optional description of the fabric / cluster covered by this profile"
            rows="2"
          />
        </div>

        <%!-- AI Fabric / GPU Cluster Presets --%>
        <div class="space-y-4">
          <div class="flex items-center justify-between">
            <div>
              <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                AI Fabric / GPU Cluster Preset
              </h3>
              <p class="text-xs text-sr-muted mt-0.5">
                Choose a curated telemetry bundle or customize individual OpenConfig / vendor paths.
              </p>
            </div>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-2 gap-3">
            <label
              :for={opt <- @preset_options}
              class={[
                "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
                if(@preset_value == opt.id,
                  do: "border-sr-brand bg-sr-brand/5",
                  else: "border-sr-line hover:bg-sr-subtle/50"
                )
              ]}
            >
              <input
                type="radio"
                name="form[preset]"
                value={opt.id}
                checked={@preset_value == opt.id}
                class="mt-1 accent-sr-brand"
              />
              <div>
                <div class="text-sm font-medium text-sr-ink">{opt.label}</div>
                <p class="text-xs text-sr-muted mt-0.5">{opt.description}</p>
              </div>
            </label>
          </div>

          <%!-- Preset Metric Checkboxes --%>
          <div class="rounded-lg border border-sr-line p-4 space-y-3">
            <div class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
              Preset Metric &amp; Event Signals
            </div>
            <input type="hidden" name="form[selected_metrics][]" value="" />
            <div class="grid grid-cols-1 md:grid-cols-2 gap-3">
              <label
                :for={group <- @metric_groups}
                class={[
                  "flex items-start gap-2.5 cursor-pointer rounded-md",
                  "border border-sr-line/60 p-2.5 hover:bg-sr-subtle/40"
                ]}
              >
                <input
                  type="checkbox"
                  id={"gnmi-metric-checkbox-#{group.key}"}
                  name="form[selected_metrics][]"
                  value={group.key}
                  checked={group.key in @selected_metric_keys}
                  class={ui_checkbox_class(class: "mt-0.5")}
                />
                <div>
                  <div class="text-sm font-medium text-sr-ink">{group.label}</div>
                  <div class="text-xs text-sr-muted font-mono">{group.detail}</div>
                </div>
              </label>
            </div>
          </div>

          <div :if={@preset_value == "custom"} class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <div>
              <label class="block text-sm font-medium text-sr-ink mb-1">
                Custom Subscriptions (JSON)
              </label>
              <textarea
                id="gnmi-custom-subscriptions-json"
                name="form[custom_subscriptions_json]"
                rows="6"
                class={ui_field_class(mono: true, class: "w-full text-xs py-2")}
              >{@custom_subscriptions_json}</textarea>
            </div>
            <div>
              <label class="block text-sm font-medium text-sr-ink mb-1">
                Custom Metric Mappings (JSON)
              </label>
              <textarea
                id="gnmi-custom-mappings-json"
                name="form[custom_mappings_json]"
                rows="6"
                class={ui_field_class(mono: true, class: "w-full text-xs py-2")}
              >{@custom_mappings_json}</textarea>
            </div>
          </div>

          <div :if={@preset_value != "custom"} class="text-xs text-sr-muted">
            Compiled {length(@subscriptions)} subscription(s) and {length(@metric_mappings)} metric/event mapping(s).
          </div>
        </div>

        <%!-- Transport, Port, Interval & Connection Mode --%>
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Transport &amp; Sampling
          </h3>

          <div class="grid grid-cols-1 md:grid-cols-4 gap-4">
            <div>
              <.input
                type="number"
                field={@form[:port]}
                label="gNMI Port"
                class={ui_field_class(mono: true, class: "w-full")}
                min="1"
                max="65535"
                required
              />
              <div class="mt-1.5 flex flex-wrap gap-1">
                <button
                  :for={port <- @standard_ports}
                  type="button"
                  phx-click="select_port"
                  phx-value-port={port}
                  class={[
                    "rounded px-1.5 py-0.5 text-[11px] font-mono border",
                    if(to_string(port) == @current_port,
                      do: "border-sr-brand bg-sr-brand/10 text-sr-brand",
                      else: "border-sr-line text-sr-muted hover:text-sr-ink"
                    )
                  ]}
                >
                  {port}
                </button>
              </div>
            </div>
            <div>
              <.input
                type="number"
                field={@form[:sample_interval_seconds]}
                label="Sample Interval (s)"
                class={ui_field_class(mono: true, class: "w-full")}
                min="1"
                max="3600"
                required
              />
            </div>
            <div>
              <.input
                type="number"
                field={@form[:heartbeat_interval_seconds]}
                label="Heartbeat Interval (s)"
                class={ui_field_class(mono: true, class: "w-full")}
                min="1"
                max="86400"
                required
              />
            </div>
            <div>
              <.input
                type="number"
                field={@form[:max_in_flight]}
                label="Max In-Flight"
                class={ui_field_class(mono: true, class: "w-full")}
                min="1"
                max="256"
              />
            </div>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
            <div>
              <.input
                type="select"
                field={@form[:connection_mode]}
                label="Connection Mode"
                class={ui_field_class(class: "w-full")}
                options={[
                  {"Dial-In (Collector initiates gNMI)", "dial_in"},
                  {"Dial-Out (grpctunnel mTLS)", "dial_out_grpctunnel"}
                ]}
              />
              <p :if={@connection_mode == "dial_out_grpctunnel"} class="text-xs text-sr-muted mt-1">
                Switches behind NAT/firewalls initiate OpenConfig grpctunnel sessions into the lease-owning collector.
              </p>
            </div>
            <div>
              <.input
                type="select"
                field={@form[:tls_mode]}
                label="TLS Mode"
                class={ui_field_class(class: "w-full")}
                options={[
                  {"Verified TLS (Trust Roots)", "verified_tls"},
                  {"Mutual TLS (mTLS)", "mtls"},
                  {"Skip TLS Verification", "skip_verify"}
                ]}
              />
            </div>
            <div class="flex items-end pb-2">
              <.input
                type="checkbox"
                field={@form[:require_alpn_h2]}
                label="Require TLS ALPN h2"
              />
            </div>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <.input
              type="text"
              field={@form[:ca_pem_ref]}
              label="CA Trust Ref"
              class={ui_field_class(mono: true, class: "w-full")}
              placeholder="platform-trust-roots"
            />
            <.input
              type="text"
              field={@form[:server_name_override]}
              label="TLS Server Name Override"
              class={ui_field_class(mono: true, class: "w-full")}
              placeholder="Optional SNI override"
            />
          </div>
        </div>

        <%!-- Credentials Binding --%>
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            gNMI Credentials
          </h3>
          <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <.input
              type="select"
              field={@form[:credential_secret_id]}
              label="Direct Reusable Credential (optional)"
              class={ui_field_class(class: "w-full")}
              options={@credential_options}
            />
            <.input
              type="select"
              field={@form[:credential_rule_id]}
              label="Credential Rule Override (optional)"
              class={ui_field_class(class: "w-full")}
              options={@rule_options}
            />
          </div>
          <p class="text-xs text-sr-muted">
            Raw credentials are never written to NATS KV. Collectors redeem short-lived
            scoped runtime grants at connection time.
          </p>
        </div>

        <%!-- Target SRQL Selector --%>
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Device / Tag Target Selector
          </h3>
          <div class="flex items-center gap-2">
            <div class="flex-1">
              <.input
                type="text"
                field={@form[:target_query]}
                label="Target Query (SRQL)"
                class={ui_field_class(mono: true, class: "w-full text-sm")}
                placeholder="e.g., in:devices tags.role:spine"
                required
              />
            </div>
            <.ui_icon_button
              active={@builder_open}
              aria-label="Toggle query builder"
              title="Query builder"
              type="button"
              phx-click="builder_toggle"
              class="mt-6"
            >
              <.icon name="hero-adjustments-horizontal" class="size-4" />
            </.ui_icon_button>
          </div>

          <div
            :if={@builder_open}
            class="border border-sr-line rounded-lg p-4 bg-sr-surface/50 space-y-3"
          >
            <div class="flex items-center justify-between">
              <div class="text-sm font-semibold">Query Builder</div>
              <div class="flex items-center gap-2">
                <.ui_badge :if={not @builder_sync} size="sm">Not applied</.ui_badge>
                <.ui_button
                  :if={not @builder_sync}
                  size="sm"
                  variant="ghost"
                  type="button"
                  phx-click="builder_apply"
                >
                  Apply to query
                </.ui_button>
              </div>
            </div>

            <div class="flex flex-col gap-3">
              <%= for {filter, idx} <- Enum.with_index(Map.get(@builder, "filters", [])) do %>
                <div class="flex items-center gap-3">
                  <.query_builder_pill label="Filter">
                    <.ui_inline_select
                      name={"builder[filters][#{idx}][field]"}
                      phx-change="builder_change"
                    >
                      <%= for field <- @config.filter_fields do %>
                        <option value={field} selected={filter["field"] == field}>
                          {field}
                        </option>
                      <% end %>
                    </.ui_inline_select>
                    <.ui_inline_select
                      name={"builder[filters][#{idx}][op]"}
                      class="text-xs text-sr-muted"
                      phx-change="builder_change"
                    >
                      <option value="contains" selected={(filter["op"] || "contains") == "contains"}>
                        contains
                      </option>
                      <option value="equals" selected={filter["op"] == "equals"}>
                        equals
                      </option>
                    </.ui_inline_select>
                    <.ui_inline_input
                      type="text"
                      name={"builder[filters][#{idx}][value]"}
                      value={filter["value"] || ""}
                      placeholder="value"
                      class="placeholder:text-sr-muted w-48"
                      phx-change="builder_change"
                    />
                  </.query_builder_pill>
                  <.ui_icon_button
                    size="xs"
                    aria-label="Remove filter"
                    title="Remove filter"
                    type="button"
                    phx-click="builder_remove_filter"
                    phx-value-idx={idx}
                  >
                    <.icon name="hero-x-mark" class="size-4" />
                  </.ui_icon_button>
                </div>
              <% end %>

              <button
                type="button"
                class={[
                  "inline-flex items-center gap-2 rounded-md border border-dashed",
                  "border-sr-brand/40 px-3 py-2 text-sm text-sr-brand/80",
                  "hover:bg-sr-brand/5 w-fit"
                ]}
                phx-click="builder_add_filter"
              >
                <.icon name="hero-plus" class="size-4" /> Add filter
              </button>
            </div>
          </div>

          <div
            id="gnmi-target-preview"
            class="rounded-lg border border-sr-line/60 bg-sr-subtle/30 p-3 space-y-2"
          >
            <div class="flex items-center gap-2 text-sm">
              <.icon name="hero-signal" class="size-4 text-sr-brand" />
              <span>
                <span class="font-semibold">{@target_preview.count}</span>
                <span class="text-sr-muted">device(s) match this target query</span>
              </span>
            </div>
            <div :if={@target_preview.sample != []} class="flex flex-wrap gap-1.5">
              <.ui_badge :for={dev <- @target_preview.sample} variant="ghost" size="xs">
                {dev.hostname || dev.ip || dev.uid}
              </.ui_badge>
            </div>
          </div>
        </div>

        <div class="flex justify-end gap-2 pt-4 border-t border-sr-line">
          <.link navigate={~p"/settings/networks/gnmi"}>
            <.ui_button variant="ghost">Cancel</.ui_button>
          </.link>
          <.ui_button id="gnmi-save-profile-button" type="submit" variant="primary">
            {if @show_form == :new_profile, do: "Create Profile", else: "Save Changes"}
          </.ui_button>
        </div>
      </.form>
    </.ui_panel>
    """
  end
end
