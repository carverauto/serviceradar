defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareComponents do
  @moduledoc """
  The Software tab of a device: how it stands, what to do, the packages, and
  everything technical at the end.
  """

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.SoftwarePackageComponents
  import ServiceRadarWebNGWeb.DeviceLive.SoftwareTechnicalComponents
  import ServiceRadarWebNGWeb.DeviceLive.SoftwareVulnerabilityComponents

  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareSummary

  attr(:software, :map, required: true)
  attr(:view, :map, required: true)
  attr(:commands, :map, required: true)
  attr(:loading, :boolean, default: false)
  attr(:agent?, :boolean, default: false, doc: "Whether an agent runs on the device")
  attr(:permissions, :map, required: true)
  attr(:timezone, :string, default: "Etc/UTC")

  def software_tab(assigns) do
    ~H"""
    <div id="device-software" class="space-y-4">
      <div
        :if={@loading}
        id="software-loading"
        class="flex items-center gap-3 rounded-sr-surface border border-sr-line bg-sr-surface px-4 py-6 text-sm text-sr-muted"
        role="status"
      >
        <.ui_spinner size="sm" /> Loading the software of this host
      </div>

      <div :if={not @loading} class="space-y-4">
        <.software_headline
          summary={SoftwareSummary.summarize(@software, @agent?)}
          commands={@commands}
          scan?={@agent? and @permissions.scan}
        />
        <.vulnerable_packages software={@software} timezone={@timezone} />
        <.package_list
          :if={@software.package_count > 0}
          software={@software}
          filter={@view.filter}
          timezone={@timezone}
        />
        <.technical_details
          :if={@software.scan || (@agent? and @permissions.ask)}
          software={@software}
          commands={@commands}
          ask?={@agent? and @permissions.ask}
          timezone={@timezone}
        />
      </div>
    </div>
    """
  end

  attr(:summary, :map, required: true)
  attr(:commands, :map, required: true)
  attr(:scan?, :boolean, required: true)

  defp software_headline(assigns) do
    ~H"""
    <section
      id="software-summary"
      data-tone={@summary.tone}
      class="flex flex-col gap-4 rounded-sr-surface border border-sr-line bg-sr-surface p-4 sm:flex-row sm:items-start sm:justify-between"
    >
      <div class="flex min-w-0 items-start gap-3">
        <.icon
          name={tone_icon(@summary.tone)}
          class={["mt-0.5 size-6 shrink-0", tone_class(@summary.tone)]}
        />
        <div class="min-w-0 space-y-1">
          <h2 id="software-headline" class="text-base font-semibold text-sr-ink">
            {@summary.text}
          </h2>
          <p :if={@summary.facts != []} id="software-facts" class="text-sm text-sr-muted">
            {Enum.join(@summary.facts, " · ")}
          </p>
          <ul
            :if={@summary.notes != []}
            id="software-notes"
            class={["space-y-1 text-sm text-sr-ink", length(@summary.notes) > 1 && "list-disc pl-4"]}
          >
            <li :for={note <- @summary.notes}>{note}</li>
          </ul>
          <.link
            :if={@summary.settings == :service}
            navigate={~p"/settings/security/vulnerability-service"}
            class="inline-block text-sm font-medium text-sr-brand underline"
          >
            Open the settings of the vulnerability service
          </.link>
          <.link
            :if={@summary.settings == :scans}
            navigate={~p"/settings/agents/endpoint-inventory"}
            class="inline-block text-sm font-medium text-sr-brand underline"
          >
            Open the scan settings
          </.link>
        </div>
      </div>
      <div :if={@scan?} class="shrink-0 space-y-1 pl-9 sm:pl-0 sm:text-right">
        <.ui_button
          id="software-scan"
          type="button"
          phx-click="software_scan"
          disabled={@commands.scan == :running}
          size="sm"
          variant="outline"
        >
          <.icon name="hero-arrow-path" class="size-4" /> Scan now
        </.ui_button>
        <p id="software-scan-state" role="status" class="max-w-64 text-xs text-sr-muted">
          <%= case @commands.scan do %>
            <% :running -> %>
              Scanning this host
            <% :finished -> %>
              Scan finished. New results appear here within a minute.
            <% :failed -> %>
              <span class="text-sr-danger">{@commands.scan_error}</span>
            <% :idle -> %>
          <% end %>
        </p>
      </div>
    </section>
    """
  end

  defp tone_icon(:good), do: "hero-check-circle"
  defp tone_icon(:neutral), do: "hero-information-circle"
  defp tone_icon(_attention), do: "hero-exclamation-triangle"

  defp tone_class(:good), do: "text-sr-success"
  defp tone_class(:neutral), do: "text-sr-muted"
  defp tone_class(:attention), do: "text-sr-warning"
  defp tone_class(:urgent), do: "text-sr-danger"
end
