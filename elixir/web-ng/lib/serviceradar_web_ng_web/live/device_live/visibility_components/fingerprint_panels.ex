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
    fingerprints = Fingerprints.passive_fingerprint_rows(assigns.device_row)
    dpi_rows = Fingerprints.dpi_rows(assigns.device_row)
    classification = AssetClassification.summary(assigns.device_row)

    has_classification =
      classification["device_class"] not in [nil, ""] or
        classification["observed_protocols"] != [] or
        classification["classification_evidence"] != []

    assigns =
      assigns
      |> assign(:fingerprints, fingerprints)
      |> assign(:dpi_rows, dpi_rows)
      |> assign(:classification, classification)
      |> assign(:has_classification, has_classification)
      |> assign(:has_fingerprints, fingerprints != [])
      |> assign(:has_dpi, dpi_rows != [])

    ~H"""
    <div
      :if={@has_classification or @has_fingerprints or @has_dpi}
      class="rounded-xl border border-sr-line bg-sr-surface"
    >
      <div class="px-4 py-3 border-b border-sr-line">
        <div class="flex flex-wrap items-center gap-2">
          <.icon name="hero-eye" class="size-4 text-sr-brand" />
          <span class="text-sm font-semibold">Network Visibility</span>
          <.ui_badge :if={@has_classification} size="sm" variant="info">
            Passive Classification
          </.ui_badge>
          <.ui_badge
            :if={@has_classification and @classification["disagreement"]}
            size="sm"
            variant="warning"
          >
            Disagreement
          </.ui_badge>
          <.ui_badge :if={@has_fingerprints} size="sm" variant="ghost">
            Passive fingerprint
          </.ui_badge>
          <.ui_badge :if={@has_dpi} size="sm" variant="info">DPI</.ui_badge>
        </div>
      </div>

      <.passive_classification_summary :if={@has_classification} classification={@classification} />

      <div :if={@has_fingerprints or @has_dpi} class="p-4 grid grid-cols-1 md:grid-cols-3 gap-3">
        <div
          :for={fingerprint <- @fingerprints}
          class="rounded-lg border border-sr-line bg-sr-subtle/20 p-3"
        >
          <div class="mb-2 flex items-center justify-between gap-2">
            <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
              {fingerprint.protocol}
            </span>
            <.ui_badge :if={fingerprint.source} size="xs" variant="ghost">
              {fingerprint.source}
            </.ui_badge>
          </div>
          <div class="space-y-1.5 text-sm">
            <VisibilityComponents.metadata_kv
              :for={item <- fingerprint.items}
              label={item.label}
              value={item.value}
              mono={item.mono}
              timezone={@timezone}
              time_id={
                "device-visibility-#{Values.visibility_device_key(@device_row)}-#{Values.time_key(fingerprint.protocol)}-#{Values.time_key(item.label)}"
              }
            />
          </div>
        </div>

        <div :for={dpi <- @dpi_rows} class="rounded-lg border border-sr-line bg-sr-subtle/20 p-3">
          <div class="mb-2 flex items-center justify-between gap-2">
            <span class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
              DPI {dpi.protocol}
            </span>
            <.ui_badge :if={dpi.source} size="xs" variant="info">
              {dpi.source}
            </.ui_badge>
          </div>
          <div class="space-y-1.5 text-sm">
            <VisibilityComponents.metadata_kv
              :for={item <- dpi.items}
              label={item.label}
              value={item.value}
              mono={item.mono}
              timezone={@timezone}
              time_id={
                "device-visibility-#{Values.visibility_device_key(@device_row)}-dpi-#{Values.time_key(dpi.protocol)}-#{Values.time_key(item.label)}"
              }
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:classification, :map, required: true)

  def passive_classification_summary(assigns) do
    ~H"""
    <div
      id="passive-classification-summary"
      class="p-4 border-b border-sr-line space-y-3 bg-sr-subtle/10"
    >
      <div class="flex flex-wrap items-center gap-2">
        <.ui_badge :if={@classification["device_class"]} size="sm" variant="info">
          {@classification["device_class"]}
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

      <div class="grid grid-cols-1 md:grid-cols-3 gap-3 text-sm">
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
        <div class="grid grid-cols-1 md:grid-cols-2 gap-2">
          <div
            :for={entry <- @classification["classification_evidence"]}
            class={[
              "rounded-lg border px-3 py-2 text-xs flex items-center justify-between gap-2",
              if(entry["disagreement"],
                do: "border-warning/60 bg-warning/10",
                else: "border-sr-line bg-sr-surface"
              )
            ]}
          >
            <div class="min-w-0">
              <div class="font-semibold text-sr-ink">{entry["family"]}</div>
              <div class="text-sr-muted font-mono truncate">{entry["rule_id"]}</div>
            </div>
            <div class="flex items-center gap-1.5 shrink-0">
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
        <div class="px-4 py-3 border-b border-sr-line">
          <div class="flex flex-wrap items-center gap-2">
            <.icon name="hero-finger-print" class="size-4 text-sr-brand" />
            <span class="text-sm font-semibold">Active OS fingerprint</span>
            <.ui_badge :if={@summary.source} size="sm" variant="ghost">
              {@summary.source}
            </.ui_badge>
          </div>
        </div>
        <div class="p-4 grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-3">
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
        <div class="px-4 py-3 border-b border-sr-line">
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
                <td class="text-xs font-mono">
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
end
