defmodule ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkPanel do
  @moduledoc """
  Elevated "Live SNMP Walk" workspace embedded inside the MIB Browser
  (`/diagnostics/mibs`).

  Shares `ServiceRadar.SNMP.Walk` with `POST /api/v1/snmp/walk` and
  `GET /api/v1/snmp/walk/:id`. Uses ServiceRadar `sr-*` tokens and
  `UIComponents` primitives throughout.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.UIComponents

  alias ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkResults

  @subtree_presets [
    %{label: "System", oid: "1.3.6.1.2.1.1"},
    %{label: "Interfaces", oid: "1.3.6.1.2.1.2.2"},
    %{label: "ifXTable", oid: "1.3.6.1.2.1.31.1.1"},
    %{label: "Host Resources", oid: "1.3.6.1.2.1.25"}
  ]

  @max_varbind_options [100, 250, 500, 1000]
  @timeout_options [10, 20, 30]

  @doc "Default state map for the embedded SNMP Walk workspace."
  @spec initial_state() :: map()
  def initial_state do
    %{
      open?: false,
      device_query: "",
      devices: [],
      loading_devices?: false,
      selected_device: nil,
      root_oid: "1.3.6.1.2.1.1",
      max_varbinds: 250,
      timeout_seconds: 10,
      status: :idle,
      command_id: nil,
      started_at_ms: nil,
      elapsed_ms: 0,
      result: nil,
      error: nil,
      error_code: nil,
      filter: "",
      show_raw_oids: false
    }
  end

  attr :walk, :map, required: true
  attr :selected_oid, :string, default: nil
  attr :selected_object, :map, default: nil

  def panel(assigns) do
    assigns =
      assigns
      |> assign(:subtree_presets, @subtree_presets)
      |> assign(:max_varbind_options, @max_varbind_options)
      |> assign(:timeout_options, @timeout_options)
      |> assign(:running?, assigns.walk.status == :running)
      |> assign(:loading_devices?, Map.get(assigns.walk, :loading_devices?, false))

    ~H"""
    <section
      id="mib-walk-panel"
      class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface"
    >
      <div class="flex flex-wrap items-center justify-between gap-3 border-b border-sr-line bg-gradient-to-r from-sr-brand/5 via-sr-surface to-sr-surface px-4 py-3 sm:px-5">
        <div class="flex items-center gap-3">
          <span class={[
            "inline-flex size-2.5 rounded-full transition-colors",
            cond do
              @running? -> "animate-pulse bg-sr-brand"
              is_map(@walk.result) and is_nil(@walk.error) -> "bg-emerald-500"
              not is_nil(@walk.error) -> "bg-rose-500"
              true -> "bg-sr-muted/50"
            end
          ]} />
          <div>
            <h2 class="text-sm font-semibold tracking-tight text-sr-ink">Live SNMP Walk</h2>
            <p class="text-xs text-sr-muted">
              Execute bounded walks using CNPG-managed credentials and decode varbinds against active MIB catalogs.
            </p>
          </div>
        </div>
        <div class="flex items-center gap-2">
          <.ui_badge :if={@running?} variant="info" size="xs">
            Running · {format_elapsed(@walk.elapsed_ms)}
          </.ui_badge>
          <.ui_button
            id="mib-walk-close-btn"
            type="button"
            variant="ghost"
            size="xs"
            phx-click="toggle_walk_panel"
          >
            Hide
          </.ui_button>
        </div>
      </div>

      <div class="space-y-4 p-4 sm:p-5">
        <div class="grid grid-cols-1 gap-4 rounded-sr-control border border-sr-line bg-sr-subtle/30 p-3.5 lg:grid-cols-12">
          <div class="space-y-1.5 lg:col-span-5">
            <label
              for="mib-walk-device-search"
              class="block text-[11px] font-semibold uppercase tracking-wide text-sr-muted"
            >
              Target Device
            </label>
            <form
              id="mib-walk-device-search-form"
              phx-change="walk_search_devices"
              phx-submit="walk_search_devices"
            >
              <.ui_input
                id="mib-walk-device-search"
                name="query"
                value={@walk.device_query}
                placeholder="Search hostname, IP, or UID..."
                phx-debounce="200"
                class="w-full"
                autocomplete="off"
              />
            </form>

            <div
              :if={@walk.selected_device}
              id="mib-walk-selected-device"
              class="flex flex-wrap items-center justify-between gap-2 rounded-sr-control border border-sr-brand/30 bg-sr-brand/5 px-2.5 py-1.5 text-xs"
            >
              <div class="min-w-0 truncate">
                <span class="font-semibold text-sr-ink">{@walk.selected_device.hostname}</span>
                <span class="ml-1.5 font-mono text-sr-muted">{@walk.selected_device.ip}</span>
                <span class="ml-1.5 text-[11px] text-sr-muted">
                  ({@walk.selected_device.partition})
                </span>
              </div>
              <div class="flex shrink-0 items-center gap-1.5">
                <.ui_badge
                  variant={
                    if(@walk.selected_device.credential_configured?, do: "success", else: "warning")
                  }
                  size="xs"
                >
                  {credential_badge_label(@walk.selected_device)}
                </.ui_badge>
                <button
                  id="mib-walk-clear-device"
                  type="button"
                  phx-click="walk_clear_device"
                  class="rounded px-1 text-[11px] font-medium text-sr-muted hover:text-sr-ink"
                >
                  Change
                </button>
              </div>
            </div>

            <div
              :if={is_nil(@walk.selected_device) and @loading_devices?}
              id="mib-walk-devices-loading"
              class="flex items-center gap-2 rounded-sr-control border border-sr-line bg-sr-surface px-3 py-2.5 text-xs text-sr-muted"
            >
              <.ui_spinner size="xs" />
              <span>Loading devices…</span>
            </div>

            <div
              :if={is_nil(@walk.selected_device) and not @loading_devices? and @walk.devices != []}
              id="mib-walk-device-list"
              class="max-h-40 divide-y divide-sr-line/60 overflow-y-auto rounded-sr-control border border-sr-line bg-sr-surface"
            >
              <button
                :for={dev <- @walk.devices}
                id={"mib-walk-device-#{dom_safe(dev.uid)}"}
                type="button"
                phx-click="walk_select_device"
                phx-value-uid={dev.uid}
                class="flex w-full items-center justify-between gap-2 px-2.5 py-2 text-left text-xs transition-colors hover:bg-sr-subtle/50"
              >
                <div class="min-w-0 truncate">
                  <div class="truncate font-medium text-sr-ink">{dev.hostname}</div>
                  <div class="font-mono text-[11px] text-sr-muted">
                    {dev.ip} · {dev.partition}
                  </div>
                </div>
                <.ui_badge
                  variant={if(dev.credential_configured?, do: "success", else: "outline")}
                  size="xs"
                >
                  {credential_badge_label(dev)}
                </.ui_badge>
              </button>
            </div>

            <p
              :if={is_nil(@walk.selected_device) and not @loading_devices? and @walk.devices == []}
              class="text-[11px] text-sr-muted"
            >
              No matching managed devices with an IP address found.
            </p>
          </div>

          <form
            id="mib-walk-form"
            phx-change="walk_update_form"
            phx-submit="walk_run"
            class="flex flex-col justify-between gap-3 lg:col-span-7"
          >
            <div class="space-y-1.5">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <label
                  for="mib-walk-oid-input"
                  class="text-[11px] font-semibold uppercase tracking-wide text-sr-muted"
                >
                  Root OID
                </label>
                <button
                  :if={is_binary(@selected_oid) and @selected_oid != ""}
                  id="mib-walk-use-selected-oid"
                  type="button"
                  phx-click="walk_set_oid"
                  phx-value-oid={@selected_oid}
                  class="text-[11px] font-medium text-sr-brand hover:underline"
                >
                  Use Selected OID ({selected_oid_label(@selected_oid, @selected_object)})
                </button>
              </div>
              <.ui_input
                id="mib-walk-oid-input"
                name="root_oid"
                value={@walk.root_oid}
                placeholder="1.3.6.1.2.1.1"
                mono={true}
                class="w-full"
              />
              <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
                <button
                  :for={preset <- @subtree_presets}
                  id={"mib-walk-preset-#{String.replace(preset.oid, ".", "-")}"}
                  type="button"
                  phx-click="walk_set_oid"
                  phx-value-oid={preset.oid}
                  class={[
                    "rounded-sr-control border px-2 py-0.5 text-[11px] font-medium transition-colors",
                    if(String.trim_leading(@walk.root_oid || "", ".") == preset.oid,
                      do: "border-sr-brand bg-sr-brand/10 text-sr-brand",
                      else:
                        "border-sr-line bg-sr-surface text-sr-muted hover:border-sr-brand/40 hover:text-sr-ink"
                    )
                  ]}
                >
                  {preset.label}
                  <span class="ml-1 font-mono opacity-75">.{preset.oid}</span>
                </button>
              </div>
            </div>

            <div class="flex flex-wrap items-end justify-between gap-3">
              <div class="flex flex-wrap items-end gap-2.5">
                <label class="space-y-1">
                  <span class="block text-[11px] font-medium text-sr-muted">Max varbinds</span>
                  <select
                    id="mib-walk-max-varbinds"
                    name="max_varbinds"
                    class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1.5 text-xs font-medium text-sr-ink tabular-nums outline-none focus:border-sr-brand"
                  >
                    <option
                      :for={opt <- @max_varbind_options}
                      value={opt}
                      selected={@walk.max_varbinds == opt}
                    >
                      {opt}
                    </option>
                  </select>
                </label>

                <label class="space-y-1">
                  <span class="block text-[11px] font-medium text-sr-muted">Timeout</span>
                  <select
                    id="mib-walk-timeout"
                    name="timeout_seconds"
                    class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1.5 text-xs font-medium text-sr-ink tabular-nums outline-none focus:border-sr-brand"
                  >
                    <option
                      :for={opt <- @timeout_options}
                      value={opt}
                      selected={@walk.timeout_seconds == opt}
                    >
                      {opt}s
                    </option>
                  </select>
                </label>
              </div>

              <.ui_button
                id="mib-walk-run-btn"
                type="submit"
                variant="primary"
                size="sm"
                disabled={@running? or is_nil(@walk.selected_device)}
              >
                <%= if @running? do %>
                  <.ui_spinner size="xs" class="mr-1.5" />
                  <span id="mib-walk-elapsed" class="tabular-nums">
                    Walking ({format_elapsed(@walk.elapsed_ms)})…
                  </span>
                <% else %>
                  Run Walk
                <% end %>
              </.ui_button>
            </div>
          </form>
        </div>

        <div
          :if={
            @walk.error_code == :no_snmp_credentials or
              (is_map(@walk.selected_device) and not @walk.selected_device.credential_configured?)
          }
          id="mib-walk-no-creds-alert"
          class={ui_alert_class(variant: "warning")}
        >
          <div class="flex flex-wrap items-center justify-between gap-2 text-xs">
            <p>
              <strong>No SNMP credentials configured</strong>
              for this device. Configure an SNMP profile or credential rule in CNPG before running a walk.
            </p>
            <.link
              id="mib-walk-snmp-settings-link"
              navigate="/settings/snmp"
              class="shrink-0 rounded-sr-control border border-current/30 px-2.5 py-1 font-medium hover:bg-current/10"
            >
              Configure SNMP Profiles
            </.link>
          </div>
        </div>

        <div
          :if={is_binary(@walk.error) and @walk.error_code != :no_snmp_credentials}
          id="mib-walk-error-alert"
          class={ui_alert_class(variant: "error")}
        >
          <p class="text-xs">{@walk.error}</p>
        </div>

        <div
          :if={@running? and is_nil(@walk.result)}
          id="mib-walk-loading"
          class="space-y-3 rounded-sr-control border border-sr-brand/30 bg-sr-brand/5 p-5"
        >
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div class="flex items-center gap-3">
              <.ui_spinner size="sm" />
              <div>
                <p class="text-sm font-medium text-sr-ink">
                  Running SNMP walk against {running_device_label(@walk.selected_device)} from OID <span class="font-mono">{@walk.root_oid}</span>…
                </p>
                <p class="text-xs text-sr-muted">
                  Awaiting varbinds from the executing agent.
                </p>
              </div>
            </div>
            <span
              id="mib-walk-loading-elapsed"
              class="rounded-sr-control border border-sr-line bg-sr-surface px-2 py-0.5 font-mono text-xs font-medium text-sr-ink tabular-nums"
            >
              {format_elapsed(@walk.elapsed_ms)}
            </span>
          </div>
          <div class="space-y-2 pt-1">
            <div class="h-5 animate-pulse rounded bg-sr-subtle/60" />
            <div class="h-5 animate-pulse rounded bg-sr-subtle/50" />
            <div class="h-5 animate-pulse rounded bg-sr-subtle/40" />
          </div>
        </div>

        <MibWalkResults.results :if={is_map(@walk.result)} walk={@walk} />

        <div
          :if={not @running? and is_nil(@walk.result) and is_nil(@walk.error)}
          id="mib-walk-empty"
          class="rounded-sr-control border border-dashed border-sr-line bg-sr-subtle/20 px-4 py-8 text-center"
        >
          <p class="text-sm font-medium text-sr-ink">Ready to walk a managed device</p>
          <p class="mt-1 text-xs text-sr-muted">
            Select a device above, pick a MIB tree node or quick subtree preset, and run a bounded walk.
          </p>
        </div>
      </div>
    </section>
    """
  end

  defp credential_badge_label(%{credential_configured?: true, snmp_version: ver}) when is_binary(ver) and ver != "",
    do: ver

  defp credential_badge_label(%{credential_configured?: true}), do: "Configured"
  defp credential_badge_label(_), do: "No creds"

  defp selected_oid_label(_oid, %{name: name}) when is_binary(name) and name != "", do: name
  defp selected_oid_label(oid, _), do: ".#{oid}"

  defp running_device_label(%{hostname: hostname, ip: ip})
       when is_binary(hostname) and hostname != "" and is_binary(ip) and ip != "", do: "#{hostname} (#{ip})"

  defp running_device_label(%{hostname: hostname}) when is_binary(hostname) and hostname != "", do: hostname

  defp running_device_label(%{ip: ip}) when is_binary(ip) and ip != "", do: ip
  defp running_device_label(_), do: "device"

  defp format_elapsed(ms) when is_integer(ms) and ms >= 1000, do: "#{Float.round(ms / 1000, 1)}s"

  defp format_elapsed(ms) when is_integer(ms), do: "#{ms}ms"
  defp format_elapsed(_), do: "0ms"

  defp dom_safe(value), do: value |> to_string() |> String.replace(~r/[^a-zA-Z0-9_-]/, "-")
end
