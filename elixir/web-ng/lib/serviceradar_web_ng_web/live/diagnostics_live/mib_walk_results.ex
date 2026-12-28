defmodule ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkResults do
  @moduledoc """
  Results console, client-side filtering, raw OID toggle, and JSON/CSV export
  for the embedded Live SNMP Walk workspace.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.UIComponents

  attr :walk, :map, required: true

  def results(assigns) do
    filtered_varbinds = filter_varbinds(assigns.walk.result, assigns.walk.filter)
    export_json = encode_export_json(assigns.walk.result, filtered_varbinds)
    export_csv = encode_export_csv(filtered_varbinds)

    assigns =
      assigns
      |> assign(:filtered_varbinds, filtered_varbinds)
      |> assign(:export_json, export_json)
      |> assign(:export_csv, export_csv)

    ~H"""
    <div :if={is_map(@walk.result)} id="mib-walk-results" class="space-y-3">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex flex-wrap items-center gap-2 text-xs">
          <.ui_badge variant="outline" size="sm">{@walk.result.target_ip}</.ui_badge>
          <.ui_badge
            :if={is_binary(@walk.result[:agent_id]) and @walk.result[:agent_id] != ""}
            id="mib-walk-result-agent"
            variant="ghost"
            size="sm"
            class="font-mono"
          >
            Agent: {@walk.result[:agent_id]}
          </.ui_badge>
          <.ui_badge :if={@walk.result.version} variant="ghost" size="sm">
            {@walk.result.version}
          </.ui_badge>
          <.ui_badge variant="info" size="sm" class="tabular-nums">
            {@walk.result.varbind_count} varbinds
          </.ui_badge>
          <.ui_badge
            :if={is_number(@walk.result.duration_ms)}
            variant="outline"
            size="sm"
            class="tabular-nums"
          >
            {@walk.result.duration_ms} ms
          </.ui_badge>
          <.ui_badge :if={@walk.result.truncated} variant="warning" size="sm">
            Truncated
          </.ui_badge>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <form id="mib-walk-filter-form" phx-change="walk_filter_results">
            <.ui_input
              id="mib-walk-filter-input"
              name="filter"
              value={@walk.filter}
              placeholder="Filter OID, name, or value..."
              size="xs"
              phx-debounce="150"
              class="w-48"
            />
          </form>

          <.ui_button
            id="mib-walk-toggle-raw-oids"
            type="button"
            size="xs"
            variant={if(@walk.show_raw_oids, do: "soft", else: "outline")}
            phx-click="walk_toggle_raw_oids"
          >
            {if(@walk.show_raw_oids, do: "Hide raw OIDs", else: "Show raw OIDs")}
          </.ui_button>

          <button
            id="mib-walk-copy-json"
            type="button"
            phx-hook=".MibWalkCopyJson"
            data-payload={@export_json}
            class="inline-flex items-center rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 text-xs font-medium text-sr-ink transition-colors hover:bg-sr-subtle/50"
          >
            Copy JSON
          </button>

          <button
            id="mib-walk-export-csv"
            type="button"
            phx-hook=".MibWalkExportCsv"
            data-csv={@export_csv}
            data-filename={"snmp-walk-#{dom_safe(@walk.result.target_ip || "device")}.csv"}
            class="inline-flex items-center rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 text-xs font-medium text-sr-ink transition-colors hover:bg-sr-subtle/50"
          >
            Export CSV
          </button>
        </div>
      </div>

      <div class="max-h-[26rem] overflow-auto rounded-sr-control border border-sr-line">
        <table
          id="mib-walk-results-table"
          class="min-w-full divide-y divide-sr-line text-left text-xs"
        >
          <thead class="sticky top-0 z-10 bg-sr-subtle/90 text-[11px] font-semibold uppercase tracking-wide text-sr-muted backdrop-blur">
            <tr>
              <th class="px-3 py-2">Object</th>
              <th class="px-3 py-2">Instance</th>
              <th class="px-3 py-2">Type</th>
              <th class="px-3 py-2">Value</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line bg-sr-surface tabular-nums">
            <tr
              :for={{row, idx} <- Enum.with_index(@filtered_varbinds)}
              id={"mib-walk-row-#{idx}"}
              class="transition-colors hover:bg-sr-subtle/40"
            >
              <td class="px-3 py-2 align-top">
                <button
                  id={"mib-walk-jump-#{idx}"}
                  type="button"
                  phx-click="select_oid"
                  phx-value-oid={row.oid}
                  class="text-left font-mono font-medium text-sr-brand hover:underline"
                >
                  {format_object_label(row)}
                </button>
                <div
                  :if={@walk.show_raw_oids}
                  class="mt-0.5 font-mono text-[11px] text-sr-muted"
                >
                  .{row.oid}
                </div>
              </td>
              <td class="px-3 py-2 align-top font-mono text-sr-muted">
                <%= if is_binary(row.instance) and row.instance != "" do %>
                  <span class="rounded bg-sr-subtle/70 px-1.5 py-0.5">.{row.instance}</span>
                <% else %>
                  <span>—</span>
                <% end %>
              </td>
              <td class="px-3 py-2 align-top">
                <.ui_badge :if={row.type != ""} variant={type_badge_variant(row.type)} size="xs">
                  {row.type}
                </.ui_badge>
              </td>
              <td class="max-w-md break-words px-3 py-2 align-top font-mono text-sr-ink">
                <div>{row.display_value}</div>
                <div
                  :if={@walk.show_raw_oids and row.raw_value != row.display_value}
                  class="mt-0.5 text-[11px] text-sr-muted"
                >
                  raw: {row.raw_value}
                </div>
              </td>
            </tr>
            <tr :if={@filtered_varbinds == []}>
              <td colspan="4" class="px-3 py-8 text-center text-xs text-sr-muted">
                No varbinds match the current filter.
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".MibWalkCopyJson">
        export default {
          mounted() {
            this.el.addEventListener("click", () => {
              const payload = this.el.dataset.payload || "[]"
              if (navigator.clipboard && navigator.clipboard.writeText) {
                navigator.clipboard.writeText(payload).then(() => {
                  const prev = this.el.textContent
                  this.el.textContent = "Copied"
                  setTimeout(() => { this.el.textContent = prev }, 1500)
                })
              }
            })
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".MibWalkExportCsv">
        export default {
          mounted() {
            this.el.addEventListener("click", () => {
              const csv = this.el.dataset.csv || ""
              const filename = this.el.dataset.filename || "snmp-walk.csv"
              const blob = new Blob([csv], { type: "text/csv;charset=utf-8;" })
              const url = URL.createObjectURL(blob)
              const a = document.createElement("a")
              a.href = url
              a.download = filename
              a.click()
              URL.revokeObjectURL(url)
            })
          }
        }
      </script>
    </div>
    """
  end

  defp filter_varbinds(nil, _filter), do: []
  defp filter_varbinds(%{varbinds: varbinds}, "") when is_list(varbinds), do: varbinds

  defp filter_varbinds(%{varbinds: varbinds}, filter) when is_list(varbinds) do
    needle = filter |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      varbinds
    else
      Enum.filter(varbinds, fn row ->
        haystack =
          [row[:oid], row[:module], row[:name], row[:type], row[:display_value], row[:raw_value]]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" ")
          |> String.downcase()

        String.contains?(haystack, needle)
      end)
    end
  end

  defp filter_varbinds(_, _), do: []

  defp format_object_label(%{module: mod, name: name})
       when is_binary(mod) and mod != "" and is_binary(name) and name != "", do: "#{mod}::#{name}"

  defp format_object_label(%{name: name}) when is_binary(name) and name != "", do: name
  defp format_object_label(%{oid: oid}), do: ".#{oid}"

  defp type_badge_variant(type) do
    case String.downcase(type) do
      "counter" <> _ -> "info"
      "gauge" <> _ -> "success"
      "integer" -> "primary"
      "timeticks" -> "warning"
      "object identifier" -> "outline"
      _ -> "ghost"
    end
  end

  defp dom_safe(value), do: value |> to_string() |> String.replace(~r/[^a-zA-Z0-9_-]/, "-")

  defp encode_export_json(nil, _rows), do: "[]"

  defp encode_export_json(result, rows) do
    Jason.encode!(
      %{
        target_ip: result.target_ip,
        root_oid: result.root_oid,
        version: result.version,
        duration_ms: result.duration_ms,
        truncated: result.truncated,
        varbinds: rows
      },
      pretty: true
    )
  end

  defp encode_export_csv(rows) do
    header = "oid,module,name,instance,type,display_value,raw_value\n"

    body =
      Enum.map_join(rows, "\n", fn row ->
        Enum.map_join(
          [row[:oid], row[:module], row[:name], row[:instance], row[:type], row[:display_value], row[:raw_value]],
          ",",
          &csv_escape/1
        )
      end)

    header <> body
  end

  defp csv_escape(nil), do: ""

  defp csv_escape(value) do
    str = to_string(value)

    if String.contains?(str, [",", "\"", "\n", "\r"]) do
      ~s("#{String.replace(str, "\"", "\"\"")}")
    else
      str
    end
  end
end
