defmodule ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents do
  @moduledoc """
  Transport/format pill badges, collapsible JSON/YANG tree viewer, and Device
  gNMI Capabilities / YANG Models inspector panel using pure Tailwind v4 and
  `sr-*` tokens.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [icon: 1]

  attr :transport_used, :string, default: nil
  attr :config_format, :string, default: "cli_text"
  attr :source, :string, default: nil

  def transport_badge(assigns) do
    label =
      case {assigns.transport_used, assigns.config_format} do
        {"external_ncm", _} -> external_ncm_label(assigns.source)
        {"gnmi", "cli_text"} -> "gNMI / ASCII (CLI)"
        {"gnmi", "yang_json"} -> "gNMI / YANG JSON"
        {"gnmi", _} -> "gNMI / YANG JSON_IETF"
        {"ssh", _} -> "SSH / Chasm"
        {"telnet", _} -> "Telnet / Chasm"
        _ -> "Unknown / Legacy"
      end

    tone =
      case {assigns.transport_used, assigns.config_format} do
        {"external_ncm", _} -> "border-indigo-500/30 bg-indigo-500/10 text-indigo-700"
        {"gnmi", "cli_text"} -> "border-teal-500/30 bg-teal-500/10 text-teal-700"
        {"gnmi", _} -> "border-emerald-500/30 bg-emerald-500/10 text-emerald-700"
        {"ssh", _} -> "border-sky-500/30 bg-sky-500/10 text-sky-700"
        {"telnet", _} -> "border-amber-500/30 bg-amber-500/10 text-amber-700"
        _ -> "border-sr-line bg-sr-canvas text-sr-muted"
      end

    assigns = assign(assigns, label: label, tone: tone)

    ~H"""
    <span class={[
      "inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-[11px] font-medium whitespace-nowrap",
      @tone
    ]}>
      {@label}
    </span>
    """
  end

  defp external_ncm_label("wasm:" <> plugin_id) when plugin_id != "", do: "Wasm: #{plugin_id}"

  defp external_ncm_label(source) when is_binary(source) and source != "", do: "Wasm: #{source}"

  defp external_ncm_label(_), do: "External NCM"

  attr :device_uid, :string, required: true
  attr :yang_models, :list, default: []
  attr :capabilities, :any, default: nil
  attr :can_run_diag, :boolean, default: false
  attr :can_restore, :boolean, default: false

  def capabilities_panel(assigns) do
    caps = assigns.capabilities || %{}
    models = cap_field(caps, "supported_models") || assigns.yang_models || []
    eligibility = cap_field(caps, "config_eligibility") || "unverified"
    {elig_label, elig_tone} = eligibility_badge(eligibility)
    read_verified? = cap_field(caps, "read_verified") == true
    device_write? = cap_field(caps, "device_write_enabled") == true
    profile_write? = cap_field(caps, "profile_write_enabled") == true
    needs_probe? = cap_field(caps, "needs_probe") == true

    assigns =
      assign(assigns,
        caps: caps,
        display_models: models,
        elig_label: elig_label,
        elig_tone: elig_tone,
        read_verified?: read_verified?,
        device_write?: device_write?,
        profile_write?: profile_write?,
        needs_probe?: needs_probe?,
        has_caps?: is_map(assigns.capabilities) and map_size(assigns.capabilities) > 0
      )

    ~H"""
    <div
      id="ncm-gnmi-capabilities-panel"
      class="rounded-sr-panel border border-sr-line bg-sr-surface p-4"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div>
          <div class="flex items-center gap-2">
            <h3 class="text-sm font-semibold text-sr-ink">gNMI Capabilities &amp; YANG Models</h3>
            <span
              id="ncm-gnmi-eligibility-badge"
              class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-[11px] font-medium",
                @elig_tone
              ]}
            >
              Config Eligibility: {@elig_label}
            </span>
            <%= if @needs_probe? do %>
              <span
                id="ncm-gnmi-needs-probe-badge"
                class="inline-flex items-center rounded-full border border-amber-500/40 bg-amber-500/10 px-2 py-0.5 text-[11px] font-medium text-amber-700"
              >
                DPI gNMI Candidate &mdash; Needs Probe
              </span>
            <% end %>
          </div>
          <p class="text-xs text-sr-muted">
            Discovered OpenConfig/YANG models and supported encodings for {@device_uid}.
            <%= if @profile_write? do %>
              <span class="font-medium text-emerald-700">(Write granted by matching NCM profile)</span>
            <% end %>
          </p>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <%= if @can_restore && (@read_verified? || @device_write?) do %>
            <button
              id="ncm-toggle-gnmi-write"
              type="button"
              phx-click="toggle_gnmi_write"
              phx-value-device_uid={@device_uid}
              phx-value-enabled={to_string(not @device_write?)}
              class="inline-flex items-center gap-1.5 rounded-sr-control border border-sr-line bg-sr-canvas px-3 py-1.5 text-xs font-medium text-sr-ink hover:bg-sr-surface"
            >
              {if(@device_write?, do: "Disable gNMI Writes", else: "Enable gNMI Writes")}
            </button>
          <% end %>
          <%= if @can_run_diag do %>
            <button
              id="ncm-probe-capabilities"
              type="button"
              phx-click="probe_capabilities"
              phx-value-device_uid={@device_uid}
              class="inline-flex items-center gap-1.5 rounded-sr-control border border-sr-line bg-sr-canvas px-3 py-1.5 text-xs font-medium text-sr-ink hover:bg-sr-surface"
            >
              <.icon name="hero-signal" class="h-3.5 w-3.5" /> Probe Capabilities
            </button>
          <% end %>
        </div>
      </div>

      <%= if @has_caps? do %>
        <div class="mt-3 flex flex-wrap gap-3 text-xs text-sr-muted">
          <span>
            gNMI Support:
            <strong class="text-sr-ink">
              {if(cap_field(@caps, "supported") == true,
                do: "Supported",
                else: "Not Verified / Unsupported"
              )}
            </strong>
          </span>
          <span>
            gNMI Version:
            <strong class="text-sr-ink">{cap_field(@caps, "gnmi_version") || "unknown"}</strong>
          </span>
          <span>
            Encodings:
            <strong class="text-sr-ink">
              {Enum.join(cap_field(@caps, "supported_encodings") || [], ", ")}
            </strong>
          </span>
        </div>
        <%= if cap_field(@caps, "error_code") || cap_field(@caps, "error_detail") do %>
          <div
            id="ncm-gnmi-capabilities-error"
            class="mt-2 rounded-sr-control border border-red-400/40 bg-red-500/10 px-3 py-2 text-xs text-red-700"
          >
            {cap_field(@caps, "error_detail") || cap_field(@caps, "error_code")}
          </div>
        <% end %>
      <% end %>

      <%= if @display_models != [] do %>
        <div class="mt-3 max-h-48 overflow-y-auto rounded-sr-control border border-sr-line bg-sr-canvas">
          <table class="w-full text-left text-xs">
            <thead class="border-b border-sr-line text-sr-muted">
              <tr>
                <th class="px-2.5 py-1.5 font-medium">Model</th>
                <th class="px-2.5 py-1.5 font-medium">Organization</th>
                <th class="px-2.5 py-1.5 font-medium">Version</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-sr-line/40">
              <%= for model <- @display_models do %>
                <tr>
                  <td class="px-2.5 py-1 font-mono text-sr-ink">{cap_field(model, "name")}</td>
                  <td class="px-2.5 py-1 text-sr-muted">{cap_field(model, "organization")}</td>
                  <td class="px-2.5 py-1 font-mono text-sr-muted">{cap_field(model, "version")}</td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% else %>
        <p class="mt-3 text-xs text-sr-muted">No YANG models captured yet for this device.</p>
      <% end %>
    </div>
    """
  end

  defp eligibility_badge("write_enabled"),
    do: {"Write Enabled", "border-emerald-500/30 bg-emerald-500/10 text-emerald-700"}

  defp eligibility_badge("read_verified"), do: {"Read Verified", "border-sky-500/30 bg-sky-500/10 text-sky-700"}

  defp eligibility_badge(_), do: {"Unverified", "border-amber-500/30 bg-amber-500/10 text-amber-700"}

  defp cap_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(map, fn
          {k, v} when is_atom(k) -> if Atom.to_string(k) == key, do: v
          _ -> nil
        end)
    end
  end

  defp cap_field(_, _), do: nil

  attr :json_text, :string, required: true
  attr :label, :string, default: "YANG JSON Tree"

  def yang_tree_viewer(assigns) do
    parsed =
      case Jason.decode(assigns.json_text || "") do
        {:ok, value} -> {:ok, value}
        _ -> :error
      end

    assigns = assign(assigns, :parsed, parsed)

    ~H"""
    <details open class="rounded-sr-control border border-sr-line bg-sr-canvas p-2 text-xs">
      <summary class="cursor-pointer font-medium text-sr-ink">{@label}</summary>
      <%= case @parsed do %>
        <% {:ok, value} -> %>
          <div class="mt-1.5 space-y-1 font-mono text-[11px]">
            <.json_node value={value} />
          </div>
        <% :error -> %>
          <pre class="mt-1.5 overflow-x-auto font-mono text-[11px] text-sr-muted">{@json_text}</pre>
      <% end %>
    </details>
    """
  end

  attr :value, :any, required: true

  defp json_node(%{value: value} = assigns) when is_map(value) do
    ~H"""
    <div class="space-y-0.5 pl-3 border-l border-sr-line/60">
      <%= for {k, v} <- Enum.sort_by(@value, fn {key, _} -> to_string(key) end) do %>
        <%= if is_map(v) or is_list(v) do %>
          <details>
            <summary class="cursor-pointer text-sr-ink">{k}</summary>
            <.json_node value={v} />
          </details>
        <% else %>
          <div class="flex gap-1.5">
            <span class="text-sr-muted">{k}:</span>
            <span class="text-sr-ink">{inspect(v)}</span>
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp json_node(%{value: value} = assigns) when is_list(value) do
    ~H"""
    <div class="space-y-0.5 pl-3 border-l border-sr-line/60">
      <%= for {item, idx} <- Enum.with_index(@value) do %>
        <%= if is_map(item) or is_list(item) do %>
          <details>
            <summary class="cursor-pointer text-sr-muted">[{idx}]</summary>
            <.json_node value={item} />
          </details>
        <% else %>
          <div class="text-sr-ink">[{idx}] {inspect(item)}</div>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp json_node(assigns) do
    ~H"""
    <span class="text-sr-ink">{inspect(@value)}</span>
    """
  end
end
