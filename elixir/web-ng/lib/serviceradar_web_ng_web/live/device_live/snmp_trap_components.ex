defmodule ServiceRadarWebNGWeb.DeviceLive.SnmpTrapComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.SNMP.MibTranslator
  alias ServiceRadarWebNGWeb.ObservabilityPaths

  attr(:traps, :list, required: true)
  attr(:error, :string, default: nil)
  attr(:loading, :boolean, default: false)
  attr(:pagination, :map, default: %{})
  attr(:pagination_page, :integer, default: 1)
  attr(:device_uid, :string, required: true)
  attr(:query, :string, required: true)
  attr(:limit, :integer, required: true)
  attr(:timezone, :string, default: "Etc/UTC")

  def snmp_traps_tab_content(assigns) do
    ~H"""
    <div id="device-snmp-traps" class="rounded-xl border border-sr-line bg-sr-surface">
      <div class="px-4 py-3 border-b border-sr-line flex items-center justify-between gap-3">
        <div class="flex items-center gap-2">
          <.icon name="hero-radio" class="size-4 text-sr-brand" />
          <span class="text-sm font-semibold">SNMP Traps</span>
          <span class="text-xs text-sr-muted">({length(@traps)} rows)</span>
        </div>
        <.link
          id="device-snmp-traps-observability-link"
          navigate={ObservabilityPaths.path("logs", %{q: @query})}
          class="text-xs text-sr-brand hover:underline"
        >
          Open in Observability → SNMP
        </.link>
      </div>

      <div class="p-4">
        <div :if={is_binary(@error)} class="mb-3 text-xs text-error">{@error}</div>

        <%= if @loading do %>
          <div class="flex items-center gap-2 text-sm text-sr-muted">
            <.ui_spinner size="sm" /> Loading SNMP traps...
          </div>
        <% else %>
          <%= if @traps == [] and is_nil(@error) do %>
            <div class="text-sm text-sr-muted">No SNMP traps found for this device.</div>
          <% else %>
            <div class="sr-ui-table-shell">
              <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
                <thead>
                  <tr>
                    <th class="w-40">Time</th>
                    <th class="w-28">Severity</th>
                    <th class="w-56">Trap</th>
                    <th>Message</th>
                    <th class="w-20 text-right"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={{trap, index} <- Enum.with_index(@traps)} id={"device-snmp-trap-#{index}"}>
                    <td class="whitespace-nowrap text-xs font-mono">
                      <.user_time
                        id={"device-snmp-trap-#{trap_time_key(trap, index)}-timestamp"}
                        value={trap_timestamp(trap)}
                        timezone={@timezone}
                        style={:compact}
                      />
                    </td>
                    <td class="whitespace-nowrap text-xs">
                      <.ui_badge variant={trap_severity_variant(trap)} size="xs">
                        {trap_severity_label(trap)}
                      </.ui_badge>
                    </td>
                    <td class="text-xs">
                      <div
                        class="font-medium text-sr-ink truncate max-w-[16rem]"
                        title={trap_name_label(trap)}
                      >
                        {trap_name_label(trap)}
                      </div>
                      <div
                        :if={trap_module_label(trap)}
                        class="font-mono text-[11px] text-sr-muted truncate max-w-[16rem]"
                      >
                        {trap_module_label(trap)}
                      </div>
                    </td>
                    <td class="text-xs truncate max-w-[38rem]" title={trap_message(trap)}>
                      {trap_message(trap)}
                    </td>
                    <td class="text-right">
                      <.ui_button
                        :if={trap_id(trap) != "unknown"}
                        navigate={~p"/logs/#{trap_id(trap)}"}
                        size="xs"
                        variant="ghost"
                      >
                        Details
                      </.ui_button>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>

            <div class="pt-3 border-t border-sr-line mt-3">
              <.ui_pagination
                prev_cursor={Map.get(@pagination, "prev_cursor")}
                next_cursor={Map.get(@pagination, "next_cursor")}
                limit={@limit}
                current_page={@pagination_page}
                result_count={length(@traps)}
              />
            </div>
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  defp trap_timestamp(trap) when is_map(trap) do
    Map.get(trap, "observed_timestamp") || Map.get(trap, "timestamp") || Map.get(trap, "time")
  end

  defp trap_id(trap) when is_map(trap) do
    case Map.get(trap, "id") do
      nil -> "unknown"
      id when is_binary(id) -> id
      id -> to_string(id)
    end
  end

  defp trap_id(_trap), do: "unknown"

  defp trap_meta(trap) when is_map(trap) do
    attrs =
      case Map.get(trap, "attributes") do
        %{} = map -> map
        json when is_binary(json) -> parse_json_map(json)
        _ -> %{}
      end

    snmp = Map.get(attrs, "snmp") || %{}
    Map.get(snmp, "trap") || %{}
  end

  defp trap_meta(_trap), do: %{}

  defp trap_name_label(trap) do
    meta = trap_meta(trap)
    name = Map.get(meta, "name")
    event_name = Map.get(trap, "event_name")

    cond do
      is_binary(name) and name != "" ->
        name

      is_binary(event_name) and event_name != "" and not numeric_oid?(event_name) ->
        event_name

      true ->
        "Unresolved trap"
    end
  end

  defp trap_module_label(trap) do
    case Map.get(trap_meta(trap), "module") do
      mod when is_binary(mod) and mod != "" -> mod
      _ -> nil
    end
  end

  defp trap_severity_label(trap) do
    severity =
      Map.get(trap_meta(trap), "severity") ||
        Map.get(trap, "severity_text") ||
        "informational"

    severity
    |> to_string()
    |> String.trim()
    |> String.upcase()
    |> String.slice(0, 8)
    |> case do
      "" -> "INFO"
      "INFORMATIONAL" -> "INFO"
      value -> value
    end
  end

  defp trap_severity_variant(trap) do
    raw =
      Map.get(trap_meta(trap), "severity") ||
        Map.get(trap, "severity_text") ||
        ""

    case raw |> to_string() |> String.trim() |> String.downcase() do
      value when value in ["critical", "fatal", "error"] -> "error"
      value when value in ["high", "medium", "warn", "warning"] -> "warning"
      value when value in ["low", "info", "informational"] -> "info"
      _ -> "ghost"
    end
  end

  defp trap_message(trap) do
    translated =
      if is_binary(Map.get(trap_meta(trap), "name")) do
        trap
      else
        MibTranslator.translate_log(trap)
      end

    translated
    |> first_present(["body", "message", "short_message"])
    |> present_or_dash()
    |> String.replace_prefix("SNMP trap ", "")
    |> SecretRedaction.redact_text()
    |> String.slice(0, 300)
  end

  defp first_present(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(map, key) do
        nil -> nil
        "" -> nil
        value -> value
      end
    end)
  end

  defp present_or_dash(nil), do: "—"
  defp present_or_dash(""), do: "—"
  defp present_or_dash(value) when is_binary(value), do: value
  defp present_or_dash(value), do: to_string(value)

  defp numeric_oid?(value) do
    Regex.match?(~r/\A\.?\d+(?:\.\d+)+\z/, String.trim(value))
  end

  defp parse_json_map(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp trap_time_key(trap, index) do
    [Map.get(trap, "id"), Map.get(trap, :id)]
    |> Enum.find_value(&id_fragment/1)
    |> Kernel.||(Integer.to_string(index))
  end

  defp id_fragment(value) when value in [nil, ""], do: nil

  defp id_fragment(value) do
    case value |> to_string() |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-") |> String.trim("-") do
      "" -> nil
      fragment -> fragment
    end
  end
end
