defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.FingerprintPanels do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Fingerprints
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values

  attr(:device_row, :map, required: true)
  attr(:timezone, :string, default: "Etc/UTC")

  def network_visibility_section(assigns) do
    classification = AssetClassification.summary(assigns.device_row)
    chain = Fingerprints.classification_chain(assigns.device_row)
    type_override = Fingerprints.authoritative_type_override(assigns.device_row, classification)
    dpi_table_rows = Fingerprints.dpi_table_rows(assigns.device_row)
    os_ensemble = Fingerprints.passive_os_ensemble(assigns.device_row)
    pivots = Fingerprints.passive_fingerprint_pivots(assigns.device_row)
    recog_rows = Fingerprints.passive_recog_table_rows(assigns.device_row)
    dhcp = Fingerprints.dhcp_identity_attributes(assigns.device_row)

    has_classification =
      classification["device_class"] not in [nil, ""] or
        classification["observed_protocols"] != [] or
        classification["classification_evidence"] != []

    has_chain = is_map(chain)
    has_dpi = dpi_table_rows != []
    has_os = not is_nil(os_ensemble)
    has_pivots = pivots != []
    has_recog = recog_rows != []
    has_dhcp = not is_nil(dhcp)
    has_any = has_classification or has_chain or has_dpi or has_os or has_pivots or has_recog or has_dhcp

    assigns =
      assigns
      |> assign(:classification, classification)
      |> assign(:chain, chain)
      |> assign(:type_override, type_override)
      |> assign(:dpi_table_rows, dpi_table_rows)
      |> assign(:os_ensemble, os_ensemble)
      |> assign(:pivots, pivots)
      |> assign(:recog_rows, recog_rows)
      |> assign(:dhcp, dhcp)
      |> assign(:has_classification, has_classification)
      |> assign(:has_chain, has_chain)
      |> assign(:has_dpi, has_dpi)
      |> assign(:has_os, has_os)
      |> assign(:has_pivots, has_pivots)
      |> assign(:has_recog, has_recog)
      |> assign(:has_dhcp, has_dhcp)
      |> assign(:has_any, has_any)
      |> assign(:device_key, Values.visibility_device_key(assigns.device_row))

    ~H"""
    <div :if={@has_any} class="rounded-xl border border-sr-line bg-sr-surface">
      <div class="border-b border-sr-line px-4 py-3">
        <div class="flex flex-wrap items-center gap-2">
          <.icon name="hero-eye" class="size-4 text-sr-brand" />
          <span class="text-sm font-semibold">Network Visibility</span>
          <.ui_badge :if={@has_classification or @has_chain} size="sm" variant="info">
            Passive Classification
          </.ui_badge>
          <.ui_badge
            :if={
              (@has_classification and @classification["disagreement"]) or
                (@has_os and @os_ensemble.disagreement)
            }
            size="sm"
            variant="warning"
          >
            Disagreement
          </.ui_badge>
          <.ui_badge :if={@has_os or @has_pivots or @has_recog} size="sm" variant="ghost">
            Passive fingerprint
          </.ui_badge>
          <.ui_badge :if={@has_dpi} size="sm" variant="info">
            DPI ({length(@dpi_table_rows)})
          </.ui_badge>
          <.ui_badge :if={@has_dhcp and @dhcp.mac_randomized} size="sm" variant="warning">
            Randomized MAC
          </.ui_badge>
        </div>
      </div>

      <.passive_classification_summary
        :if={@has_classification}
        classification={@classification}
        override={@type_override}
      />

      <.classification_chain_panel
        :if={@has_chain}
        chain={@chain}
        override={@type_override}
        timezone={@timezone}
        device_key={@device_key}
      />

      <.dpi_protocols_table
        :if={@has_dpi}
        rows={@dpi_table_rows}
        timezone={@timezone}
        device_key={@device_key}
      />

      <div
        :if={@has_os or @has_pivots or @has_dhcp}
        class="grid grid-cols-1 gap-3 border-b border-sr-line p-4 md:grid-cols-2 xl:grid-cols-3"
      >
        <.passive_os_card
          :if={@has_os}
          os={@os_ensemble}
          timezone={@timezone}
          device_key={@device_key}
        />
        <.fingerprint_pivots_card :if={@has_pivots} pivots={@pivots} />
        <.dhcp_identity_card
          :if={@has_dhcp}
          dhcp={@dhcp}
          timezone={@timezone}
          device_key={@device_key}
        />
      </div>

      <.passive_recog_table
        :if={@has_recog}
        rows={@recog_rows}
        timezone={@timezone}
        device_key={@device_key}
      />
    </div>
    """
  end

  attr(:chain, :map, required: true)
  attr(:override, :map, default: nil)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:device_key, :string, default: "device")

  defp classification_chain_panel(assigns) do
    signals = Map.get(assigns.chain, "signals", [])
    tier = Map.get(assigns.chain, "confidence_tier") || "none"

    assigns =
      assigns
      |> assign(:signals, signals)
      |> assign(:tier, tier)

    ~H"""
    <div id="classification-decision-chain" class="space-y-3 border-b border-sr-line p-4">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-2">
          <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
            Classification Decision Chain
          </span>
          <.ui_badge size="xs" variant={tier_badge_variant(@tier)}>
            Tier: {@tier}
          </.ui_badge>
          <.ui_badge :if={@override} size="xs" variant="warning">
            {@override.label}
          </.ui_badge>
          <.ui_badge :if={@chain["winning_family"] && !@override} size="xs" variant="info">
            Winner: {@chain["winning_family"]}
          </.ui_badge>
          <.ui_badge :if={@chain["winning_family"] && @override} size="xs" variant="ghost">
            Passive guess: {@chain["winning_family"]}
          </.ui_badge>
          <.ui_badge :if={@chain["rule_pack_version"]} size="xs" variant="ghost">
            Pack {@chain["rule_pack_version"]}
          </.ui_badge>
        </div>
        <span :if={@chain["winning_rule_id"]} class="font-mono text-[11px] text-sr-muted">
          {@chain["winning_rule_id"]}
        </span>
      </div>

      <div :if={@signals != []} class="overflow-x-auto">
        <table class={ui_table_class(size: "xs", zebra: true, class: "w-full")}>
          <thead>
            <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
              <th>Family</th>
              <th>Signal</th>
              <th>Value</th>
              <th class="text-right">Weight</th>
              <th class="text-right">Confidence</th>
              <th>Sensor</th>
              <th>Status</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={sig <- @signals}>
              <td class="font-mono text-xs text-sr-ink">{sig["family"] || "-"}</td>
              <td class="font-mono text-xs text-sr-muted">{sig["signal"] || "-"}</td>
              <td
                class="max-w-[14rem] truncate font-mono text-xs text-sr-ink"
                title={to_string(sig["value"] || "")}
              >
                {sig["value"] || "-"}
              </td>
              <td class="text-right font-mono text-xs tabular-nums">
                {format_ratio(sig["authority_weight"])}
              </td>
              <td class="text-right font-mono text-xs tabular-nums">
                {format_ratio(sig["confidence"])}
              </td>
              <td class="font-mono text-[11px] text-sr-muted">
                {format_sensor(sig["source_agent_id"], sig["interface"])}
              </td>
              <td>
                <%= cond do %>
                  <% sig["selected"] == true && @override -> %>
                    <.ui_badge size="xs" variant="warning">Overridden</.ui_badge>
                  <% sig["selected"] == true -> %>
                    <.ui_badge size="xs" variant="success">Winning</.ui_badge>
                  <% sig["disagreement"] == true -> %>
                    <.ui_badge size="xs" variant="warning">Conflict</.ui_badge>
                  <% true -> %>
                    <.ui_badge size="xs" variant="ghost">Corroborating</.ui_badge>
                <% end %>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr(:rows, :list, required: true)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:device_key, :string, default: "device")

  defp dpi_protocols_table(assigns) do
    ~H"""
    <div id="dpi-protocols-table" class="space-y-2 border-b border-sr-line p-4">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          Observed L7 Protocols
        </span>
        <span class="text-[11px] text-sr-muted">{length(@rows)} protocol(s)</span>
      </div>

      <div class="overflow-x-auto">
        <table class={ui_table_class(size: "xs", zebra: true, class: "w-full")}>
          <thead>
            <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
              <th>Protocol</th>
              <th>Category</th>
              <th>Sensitivity</th>
              <th class="text-right">Count</th>
              <th class="text-right">Confidence</th>
              <th>Sensor</th>
              <th>Last Observed</th>
              <th class="text-right">Peers</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <td>
                <div class="font-medium text-sr-ink">{row.label}</div>
                <div class="font-mono text-[11px] text-sr-muted">{row.protocol}</div>
              </td>
              <td>
                <.ui_badge size="xs" variant={category_badge_variant(row.category)}>
                  {category_label(row.category)}
                </.ui_badge>
              </td>
              <td>
                <.ui_badge size="xs" variant={sensitivity_badge_variant(row.sensitivity)}>
                  {row.sensitivity}
                </.ui_badge>
              </td>
              <td class="text-right font-mono text-xs tabular-nums">
                {Values.format_metadata_value(row.count)}
              </td>
              <td class="text-right font-mono text-xs tabular-nums">
                {Values.format_metadata_value(row.confidence)}
              </td>
              <td class="font-mono text-[11px] text-sr-muted">
                {format_sensor(row.source, row.interface)}
              </td>
              <td class="font-mono text-xs">
                <.user_time
                  id={"device-dpi-#{@device_key}-#{Values.time_key(row.protocol)}"}
                  value={row.last_observed_at}
                  timezone={@timezone}
                  style={:compact}
                  fallback="-"
                />
              </td>
              <td class="text-right">
                <.link
                  navigate={~p"/devices?#{%{q: row.drilldown_query}}"}
                  class="text-xs font-medium text-sr-brand hover:underline"
                >
                  Find peers
                </.link>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr(:os, :map, required: true)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:device_key, :string, default: "device")

  defp passive_os_card(assigns) do
    ~H"""
    <div id="passive-os-ensemble" class="rounded-lg border border-sr-line bg-sr-subtle/20 p-3">
      <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          Passive OS Ensemble
        </span>
        <div class="flex items-center gap-1">
          <.ui_badge :if={@os.disagreement} size="xs" variant="warning">
            Disagreement
          </.ui_badge>
          <.ui_badge
            :if={not @os.disagreement and not is_nil(@os.agreement_count)}
            size="xs"
            variant="success"
          >
            Agree ({@os.agreement_count})
          </.ui_badge>
          <.ui_badge :if={@os.source} size="xs" variant="ghost">{@os.source}</.ui_badge>
        </div>
      </div>

      <div class="space-y-1.5 text-sm">
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@os.family)}
          label="OS family"
          value={@os.family}
          href={~p"/devices?#{%{q: "in:devices passive_os:#{@os.family}"}}"}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@os.name)}
          label="OS name"
          value={@os.name}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@os.version_range)}
          label="Version range"
          value={@os.version_range}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@os.confidence)}
          label="Confidence"
          value={@os.confidence}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@os.observed_at)}
          label="Last observed"
          value={@os.observed_at}
          mono={true}
          timezone={@timezone}
          time_id={"device-visibility-#{@device_key}-os-observed-at"}
        />
      </div>
    </div>
    """
  end

  attr(:pivots, :list, required: true)

  defp fingerprint_pivots_card(assigns) do
    ~H"""
    <div id="passive-fingerprint-pivots" class="rounded-lg border border-sr-line bg-sr-subtle/20 p-3">
      <div class="mb-2 flex items-center justify-between gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          JA4 / HASSH / Signals
        </span>
      </div>

      <div class="space-y-2 text-sm">
        <div :for={pivot <- @pivots} class="space-y-0.5">
          <div class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">{pivot.label}</span>
            <.link
              :if={pivot.pivot_prefix}
              navigate={~p"/devices?#{%{q: "in:devices #{pivot.pivot_prefix}:#{pivot.value}"}}"}
              class="text-[11px] font-medium text-sr-brand hover:underline"
            >
              Find peers
            </.link>
          </div>
          <div
            class={[
              "break-all text-xs font-medium text-sr-ink",
              pivot.mono && "font-mono"
            ]}
            title={to_string(pivot.value)}
          >
            {Values.format_metadata_value(pivot.value)}
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:dhcp, :map, required: true)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:device_key, :string, default: "device")

  defp dhcp_identity_card(assigns) do
    ~H"""
    <div id="dhcp-identity-card" class="rounded-lg border border-sr-line bg-sr-subtle/20 p-3">
      <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          DHCP Identity
        </span>
        <.ui_badge :if={@dhcp.mac_randomized} size="xs" variant="warning">
          Randomized MAC
        </.ui_badge>
      </div>

      <div
        :if={@dhcp.mac_randomized}
        class="mb-2 rounded border border-warning/40 bg-warning/10 px-2 py-1.5 text-[11px] text-warning"
      >
        Locally administered / randomized MAC detected; OUI vendor prefix is not authoritative.
      </div>

      <div class="space-y-1.5 text-sm">
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@dhcp.hostname)}
          label="Option 12 Hostname"
          value={@dhcp.hostname}
          mono={true}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@dhcp.vendor_class)}
          label="Option 60 Vendor Class"
          value={@dhcp.vendor_class}
          mono={true}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@dhcp.message_type)}
          label="Message Type"
          value={@dhcp.message_type}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@dhcp.parameter_request_list)}
          label="PRL Fingerprint"
          value={@dhcp.parameter_request_list}
          mono={true}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@dhcp.option_order)}
          label="Option Order"
          value={@dhcp.option_order}
          mono={true}
        />
        <VisibilityComponents.metadata_kv
          :if={Values.metadata_present?(@dhcp.observed_at)}
          label="Last observed"
          value={@dhcp.observed_at}
          mono={true}
          timezone={@timezone}
          time_id={"device-visibility-#{@device_key}-dhcp-observed-at"}
        />
      </div>
    </div>
    """
  end

  attr(:rows, :list, required: true)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:device_key, :string, default: "device")

  defp passive_recog_table(assigns) do
    ~H"""
    <div id="passive-recog-table" class="space-y-2 p-4">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          Passive Recog Banner Matches
        </span>
        <span class="text-[11px] text-sr-muted">{length(@rows)} match(es)</span>
      </div>

      <div class="overflow-x-auto">
        <table class={ui_table_class(size: "xs", zebra: true, class: "w-full")}>
          <thead>
            <tr class="text-[11px] uppercase tracking-wide text-sr-muted">
              <th>Protocol</th>
              <th>Product</th>
              <th>Version</th>
              <th>OS Family</th>
              <th>Source</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows}>
              <td>
                <.ui_badge size="xs" variant="ghost">{row.protocol}</.ui_badge>
              </td>
              <td class="text-xs text-sr-ink">{row.product}</td>
              <td class="font-mono text-xs text-sr-muted">{row.version}</td>
              <td class="text-xs text-sr-muted">{row.os_family}</td>
              <td class="font-mono text-[11px] text-sr-muted">{row.source || "-"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr(:classification, :map, required: true)
  attr(:override, :map, default: nil)

  def passive_classification_summary(assigns) do
    ~H"""
    <div
      id="passive-classification-summary"
      class="space-y-3 border-b border-sr-line bg-sr-subtle/10 p-4"
    >
      <div class="flex flex-wrap items-center gap-2">
        <.ui_badge :if={@classification["device_class"]} size="sm" variant="info">
          {@classification["device_class"]}
        </.ui_badge>
        <.ui_badge :if={@override} size="sm" variant="warning">
          {@override.label}
        </.ui_badge>
        <.ui_badge :if={not is_nil(@classification["purdue_level"])} size="sm" variant="ghost">
          Purdue L{@classification["purdue_level"]}
        </.ui_badge>
        <.ui_badge
          :if={not is_nil(@classification["classification_confidence"])}
          size="sm"
          variant="ghost"
        >
          Confidence {@classification["classification_confidence"]}%
        </.ui_badge>
        <.ui_badge :if={@classification["classification_pack_version"]} size="xs" variant="ghost">
          Pack {@classification["classification_pack_version"]}
        </.ui_badge>
        <.ui_badge :if={@classification["disagreement"]} size="sm" variant="warning">
          Evidence conflict
        </.ui_badge>
      </div>

      <div class="grid grid-cols-1 gap-3 text-sm md:grid-cols-3">
        <VisibilityComponents.metadata_kv
          :if={@classification["vendor_name"]}
          label="Vendor"
          value={@classification["vendor_name"]}
        />
        <VisibilityComponents.metadata_kv
          :if={@classification["model"]}
          label="Model"
          value={@classification["model"]}
        />
        <VisibilityComponents.metadata_kv
          :if={@classification["firmware_version"]}
          label="Firmware"
          value={@classification["firmware_version"]}
          mono={true}
        />
      </div>

      <div :if={@classification["observed_protocols"] != []} class="space-y-1">
        <div class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          Observed Protocols
        </div>
        <div class="flex flex-wrap gap-1.5">
          <.ui_badge
            :for={proto <- @classification["observed_protocols"]}
            size="xs"
            variant="ghost"
          >
            {proto}
          </.ui_badge>
        </div>
      </div>

      <div :if={@classification["classification_evidence"] != []} class="space-y-1.5">
        <div class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
          Classification Evidence
        </div>
        <div class="grid grid-cols-1 gap-2 md:grid-cols-2">
          <div
            :for={entry <- @classification["classification_evidence"]}
            class={[
              "flex items-center justify-between gap-2 rounded-lg border px-3 py-2 text-xs",
              if(entry["disagreement"],
                do: "border-warning/60 bg-warning/10",
                else: "border-sr-line bg-sr-surface"
              )
            ]}
          >
            <div class="min-w-0">
              <div class="font-semibold text-sr-ink">{entry["family"]}</div>
              <div class="truncate font-mono text-sr-muted">{entry["rule_id"]}</div>
            </div>
            <div class="flex shrink-0 items-center gap-1.5">
              <.ui_badge :if={entry["asset_class"]} size="xs" variant="ghost">
                {entry["asset_class"]}
              </.ui_badge>
              <.ui_badge :if={entry["disagreement"]} size="xs" variant="warning">
                Conflict
              </.ui_badge>
              <span class="font-mono text-sr-muted">{entry["weight"]}</span>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:device_row, :map, required: true)
  attr(:timezone, :string, default: "Etc/UTC")

  def active_fingerprint_tab_content(assigns) do
    summary = Fingerprints.active_fingerprint_summary(assigns.device_row)
    rows = Fingerprints.active_fingerprint_rows(assigns.device_row)

    assigns =
      assigns
      |> assign(:summary, summary)
      |> assign(:rows, rows)
      |> assign(:has_summary, summary.items != [])
      |> assign(:has_rows, rows != [])

    ~H"""
    <div class="space-y-4">
      <div :if={@has_summary} class="rounded-xl border border-sr-line bg-sr-surface">
        <div class="border-b border-sr-line px-4 py-3">
          <div class="flex flex-wrap items-center gap-2">
            <.icon name="hero-finger-print" class="size-4 text-sr-brand" />
            <span class="text-sm font-semibold">Active OS fingerprint</span>
            <.ui_badge :if={@summary.source} size="sm" variant="ghost">
              {@summary.source}
            </.ui_badge>
          </div>
        </div>
        <div class="grid grid-cols-1 gap-3 p-4 md:grid-cols-2 xl:grid-cols-3">
          <VisibilityComponents.metadata_kv
            :for={item <- @summary.items}
            label={item.label}
            value={item.value}
            mono={item.mono}
            timezone={@timezone}
            time_id={
              "device-active-fingerprint-#{Values.visibility_device_key(@device_row)}-summary-#{Values.time_key(item.label)}"
            }
          />
        </div>
      </div>

      <div class="rounded-xl border border-sr-line bg-sr-surface">
        <div class="border-b border-sr-line px-4 py-3">
          <div class="flex flex-wrap items-center gap-2">
            <.icon name="hero-server-stack" class="size-4 text-sr-brand" />
            <span class="text-sm font-semibold">Banner-grab matches</span>
            <.ui_badge :if={@has_rows} size="sm" variant="info">{length(@rows)}</.ui_badge>
          </div>
        </div>

        <div :if={!@has_rows} class="p-6 text-sm text-sr-muted">
          No active banner fingerprint evidence has been recorded for this device.
        </div>

        <div :if={@has_rows} class="overflow-x-auto">
          <table class={ui_table_class(size: "sm")}>
            <thead>
              <tr class="text-xs uppercase tracking-wide text-sr-muted">
                <th>Protocol</th>
                <th>Port</th>
                <th>Product</th>
                <th>Version</th>
                <th>OS / Vendor</th>
                <th>Source</th>
                <th>Last observed</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows}>
                <td>
                  <.ui_badge size="sm" variant="ghost">{row.protocol}</.ui_badge>
                </td>
                <td class="font-mono text-xs">{row.port}</td>
                <td>{row.product}</td>
                <td>{row.version}</td>
                <td>{row.os}</td>
                <td class="text-xs">{row.source}</td>
                <td class="font-mono text-xs">
                  <.user_time
                    id={"device-active-fingerprint-#{Values.visibility_device_key(@device_row)}-#{Values.time_key(row.protocol)}-observed-at"}
                    value={row.observed_at}
                    timezone={@timezone}
                    style={:compact}
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>
    """
  end

  defp tier_badge_variant("high"), do: "success"
  defp tier_badge_variant("medium"), do: "info"
  defp tier_badge_variant("low"), do: "warning"
  defp tier_badge_variant(_), do: "ghost"

  defp category_badge_variant("ot_ics"), do: "error"
  defp category_badge_variant("management"), do: "warning"
  defp category_badge_variant("iot_media"), do: "info"
  defp category_badge_variant("discovery"), do: "outline"
  defp category_badge_variant(_), do: "ghost"

  defp category_label("ot_ics"), do: "OT / ICS"
  defp category_label("iot_media"), do: "IoT / Media"
  defp category_label("management"), do: "Management"
  defp category_label("discovery"), do: "Discovery"
  defp category_label("it"), do: "IT"
  defp category_label(_), do: "Other"

  defp sensitivity_badge_variant("critical"), do: "error"
  defp sensitivity_badge_variant("elevated"), do: "warning"
  defp sensitivity_badge_variant(_), do: "ghost"

  defp format_ratio(nil), do: "-"
  defp format_ratio(val) when is_float(val), do: "#{round(val * 100)}%"
  defp format_ratio(val) when is_integer(val), do: "#{val}%"
  defp format_ratio(val), do: to_string(val)

  defp format_sensor(nil, nil), do: "-"
  defp format_sensor(agent, nil), do: to_string(agent)
  defp format_sensor(nil, iface), do: to_string(iface)
  defp format_sensor(agent, iface), do: "#{agent} (#{iface})"
end
