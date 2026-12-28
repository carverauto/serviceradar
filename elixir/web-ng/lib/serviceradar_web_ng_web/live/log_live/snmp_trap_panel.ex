defmodule ServiceRadarWebNGWeb.LogLive.SnmpTrapPanel do
  @moduledoc """
  Renders translated SNMP trap metadata and decoded varbinds on the log detail
  page while preserving community redaction and offering a raw OID toggle.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.UIComponents

  alias ServiceRadar.SNMP.MibTranslator

  attr :log, :map, required: true
  attr :show_raw_oids, :boolean, default: false
  attr :trap_view, :map, default: nil
  attr :device_uid, :string, default: nil

  def panel(assigns) do
    view = assigns.trap_view || MibTranslator.trap_view_model(assigns.log)
    effective_device_uid = normalize_uid(assigns.device_uid) || normalize_uid(view && view.device_uid)

    assigns =
      assigns
      |> assign(:view, view)
      |> assign(:effective_device_uid, effective_device_uid)

    ~H"""
    <section
      :if={is_map(@view)}
      id="snmp-trap-detail-panel"
      class="space-y-3 rounded-sr-surface border border-sr-line bg-sr-surface p-4 shadow-sr-surface sm:p-5"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0 space-y-1">
          <div class="flex flex-wrap items-center gap-2">
            <.ui_badge variant={severity_variant(@view.severity)}>
              {String.upcase(@view.severity)}
            </.ui_badge>
            <.ui_badge variant={if(@view.resolved?, do: "success", else: "outline")}>
              {if(@view.resolved?, do: "Resolved", else: "Unresolved")}
            </.ui_badge>
            <.ui_badge :if={@view.partial?} variant="warning">Partial decode</.ui_badge>
            <span
              :if={is_binary(@view.module) and @view.module != ""}
              class="font-mono text-xs text-sr-muted"
            >
              {@view.module}
            </span>
          </div>
          <h2 class="text-base font-semibold tracking-tight text-sr-ink">
            {trap_heading(@view)}
          </h2>
          <p
            :if={is_binary(@view.trap_oid) and @view.trap_oid != ""}
            class="font-mono text-xs text-sr-muted"
          >
            {@view.trap_oid}
          </p>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <.link
            :if={@effective_device_uid}
            id="snmp-trap-device-link"
            navigate={"/devices/#{@effective_device_uid}"}
            class="inline-flex items-center gap-1 rounded-sr-control border border-sr-line px-2.5 py-1 text-xs font-medium text-sr-brand hover:bg-sr-subtle/40"
          >
            View device
          </.link>
          <.link
            :if={is_binary(@view.trap_oid) and @view.trap_oid != ""}
            id="snmp-trap-mib-link"
            navigate={mib_browser_path(@view.trap_oid, @effective_device_uid)}
            class="inline-flex items-center gap-1 rounded-sr-control border border-sr-line px-2.5 py-1 text-xs font-medium text-sr-ink hover:bg-sr-subtle/40"
          >
            Open in MIB Browser
          </.link>
          <.ui_button
            id="snmp-trap-toggle-raw-oids"
            type="button"
            size="xs"
            variant={if(@show_raw_oids, do: "soft", else: "outline")}
            phx-click="toggle_raw_oids"
          >
            {if(@show_raw_oids, do: "Hide raw OIDs", else: "Show raw OIDs")}
          </.ui_button>
        </div>
      </div>

      <div :if={@view.varbinds != []} class="overflow-x-auto rounded-sr-control border border-sr-line">
        <table
          id="snmp-trap-varbinds-table"
          class="min-w-full divide-y divide-sr-line text-left text-sm"
        >
          <thead class="bg-sr-subtle/40 text-xs font-medium uppercase tracking-wide text-sr-muted">
            <tr>
              <th class="px-3 py-2">Object</th>
              <th :if={@show_raw_oids} class="px-3 py-2">OID</th>
              <th class="px-3 py-2">Instance</th>
              <th class="px-3 py-2">Value</th>
              <th :if={@show_raw_oids} class="px-3 py-2">Raw Value</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line bg-sr-surface">
            <tr :for={{vb, idx} <- Enum.with_index(@view.varbinds)} id={"snmp-varbind-#{idx}"}>
              <td class="px-3 py-2 font-mono text-xs text-sr-ink">
                {varbind_name(vb)}
              </td>
              <td :if={@show_raw_oids} class="px-3 py-2 font-mono text-xs text-sr-muted">
                {Map.get(vb, "oid", "—")}
              </td>
              <td class="px-3 py-2 font-mono text-xs text-sr-muted">
                {Map.get(vb, "instance") || "—"}
              </td>
              <td class="px-3 py-2 font-mono text-xs text-sr-ink">
                {Map.get(vb, "display_value") || Map.get(vb, "value") || "—"}
              </td>
              <td :if={@show_raw_oids} class="px-3 py-2 font-mono text-xs text-sr-muted">
                {Map.get(vb, "value") || "—"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  defp trap_heading(%{trap_name: name, module: mod}) when is_binary(name) and name != "" do
    if is_binary(mod) and mod != "", do: "#{mod}::#{name}", else: name
  end

  defp trap_heading(%{event_name: event}) when is_binary(event) and event != "", do: event
  defp trap_heading(%{trap_oid: oid}) when is_binary(oid) and oid != "", do: "SNMP Trap #{oid}"
  defp trap_heading(_), do: "SNMP Trap"

  defp varbind_name(vb) when is_map(vb) do
    Map.get(vb, "name") || Map.get(vb, "oid") || "varbind"
  end

  defp varbind_name(_), do: "varbind"

  defp severity_variant("fatal"), do: "error"
  defp severity_variant("critical"), do: "error"
  defp severity_variant("high"), do: "warning"
  defp severity_variant("medium"), do: "warning"
  defp severity_variant("low"), do: "info"
  defp severity_variant(_), do: "ghost"

  defp normalize_uid(uid) when is_binary(uid) do
    case String.trim(uid) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_uid(_), do: nil

  defp mib_browser_path(trap_oid, device_uid) do
    params = maybe_add_param([{"oid", trap_oid}], "device_uid", device_uid)

    "/diagnostics/mibs?" <> URI.encode_query(params)
  end

  defp maybe_add_param(params, key, value) when is_binary(value) and value != "", do: params ++ [{key, value}]

  defp maybe_add_param(params, _key, _value), do: params
end
