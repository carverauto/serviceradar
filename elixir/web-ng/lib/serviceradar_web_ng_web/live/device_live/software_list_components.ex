defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareListComponents do
  @moduledoc """
  The parts that the lists of the Software tab share: a row that opens in place,
  the vulnerabilities shown inside it, and the page buttons.
  """

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.VulnerabilitySourceComponents,
    only: [attributed?: 1, exploited_attribution: 1, source_attribution: 1]

  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareData
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareSummary

  attr(:list, :atom, required: true)
  attr(:row, :map, required: true)
  attr(:details, :map, default: nil, doc: "The opened package, if any")
  attr(:columns, :string, required: true, doc: "The grid columns of wide screens")
  slot(:inner_block, required: true, doc: "The cells of the row")
  slot(:opened, required: true)

  def software_row(assigns) do
    key = SoftwareData.row_key(assigns.list, assigns.row)

    assigns =
      assign(assigns,
        key: key,
        id: "software-#{assigns.list}-#{key}",
        open?: match?(%{list: list, key: ^key} when list == assigns.list, assigns.details)
      )

    ~H"""
    <li id={@id} class="border-t border-sr-line first:border-t-0">
      <button
        type="button"
        phx-click="software_toggle"
        phx-value-list={@list}
        phx-value-key={@key}
        aria-expanded={to_string(@open?)}
        aria-controls={"#{@id}-details"}
        class={[
          "flex w-full cursor-pointer items-center gap-3 px-4 py-2.5 text-left text-sm text-sr-ink",
          "hover:bg-sr-subtle/60 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-sr-brand"
        ]}
      >
        <span class={["grid min-w-0 flex-1 gap-x-4 gap-y-1 md:items-center", @columns]}>
          {render_slot(@inner_block)}
        </span>
        <.icon
          name="hero-chevron-down"
          class={["size-4 shrink-0 text-sr-muted transition-transform", @open? && "rotate-180"]}
        />
      </button>
      <div
        :if={@open?}
        id={"#{@id}-details"}
        class="space-y-4 border-l-2 border-sr-brand bg-sr-subtle px-4 py-3"
      >
        {render_slot(@opened)}
      </div>
    </li>
    """
  end

  attr(:details, :map, required: true)

  def vulnerability_list(assigns) do
    ~H"""
    <div :if={@details.total > 0} data-testid="software-vulnerabilities">
      <ul class="divide-y divide-sr-line">
        <li
          :for={vulnerability <- @details.rows}
          id={"software-vulnerability-#{vulnerability.id}"}
          class="grid gap-x-4 gap-y-1 py-2 text-sm first:pt-0 md:grid-cols-[minmax(0,1.4fr)_minmax(0,1.8fr)_minmax(0,1fr)] md:items-center"
        >
          <div class="flex flex-wrap items-center gap-2">
            <.vulnerability_id vulnerability={vulnerability} />
            <.severity severity={vulnerability.severity} score={vulnerability.score} />
            <.exploited :if={vulnerability.exploited} />
            <.ui_badge :if={vulnerability.list == :possible} size="xs" variant="outline">
              Not certain
            </.ui_badge>
            <.origin_unknown :if={vulnerability[:origin_unknown]} />
            <.vulnerability_sources vulnerability={vulnerability} />
          </div>
          <p class="break-words text-sr-ink">{vulnerability.title}</p>
          <p class="text-xs text-sr-muted">
            <span :if={vulnerability.fixed_version} class="break-all">
              Fixed in {vulnerability.fixed_version}.
            </span>
            <span :if={is_nil(vulnerability.fixed_version)}>No fix available yet.</span>
            <span :if={vulnerability.unconfirmed}>
              {" The latest check could not confirm this."}
            </span>
          </p>
        </li>
      </ul>
      <.software_pager
        id="software-vulnerabilities-pager"
        event="software_details_page"
        page={@details.page}
        total={@details.total}
        label="vulnerabilities"
        class="px-0 pb-0"
      />
    </div>
    """
  end

  attr(:vulnerability, :map, required: true)

  def vulnerability_id(assigns) do
    ~H"""
    <.link
      :if={web_address?(@vulnerability.url)}
      href={@vulnerability.url}
      target="_blank"
      rel="noopener noreferrer"
      class="font-medium text-sr-brand underline"
    >
      {@vulnerability.id}
    </.link>
    <span :if={not web_address?(@vulnerability.url)} class="font-medium text-sr-ink">
      {@vulnerability.id}
    </span>
    """
  end

  attr(:vulnerability, :map, required: true)

  @doc """
  Where a vulnerability is known from: the catalogs that list it as exploited,
  the sources of its data that need attribution, and its EPSS score.
  """
  def vulnerability_sources(assigns) do
    assigns =
      assign(assigns,
        exploited: assigns.vulnerability[:exploited_sources] || [],
        sources: Enum.filter(assigns.vulnerability[:sources] || [], &attributed?/1),
        epss: assigns.vulnerability[:epss_score]
      )

    ~H"""
    <.exploited_attribution sources={@exploited} />
    <.source_attribution :for={source <- @sources} source={source} />
    <span :if={@epss} class="text-xs text-sr-muted" title="Exploit Prediction Scoring System">
      EPSS {format_epss(@epss)}
    </span>
    """
  end

  @doc "A package that the scanner did not say the origin of."
  def origin_unknown(assigns) do
    ~H"""
    <.ui_badge
      size="xs"
      variant="ghost"
      title="The scanner did not report where this package was built; it was judged as a package of its distribution."
    >
      Origin unknown
    </.ui_badge>
    """
  end

  attr(:severity, :string, required: true)
  attr(:score, :float, default: nil)

  def severity(assigns) do
    ~H"""
    <span class={["border px-2 py-1 text-xs", severity_class(@severity)]}>
      {severity_label(@severity)}<span :if={@score}>&nbsp;{Float.round(@score, 1)}</span>
    </span>
    """
  end

  def exploited(assigns) do
    ~H"""
    <span class="sr-sev-critical border px-2 py-1 text-xs">Actively exploited</span>
    """
  end

  attr(:id, :string, required: true)
  attr(:event, :string, default: "software_page")
  attr(:list, :atom, default: nil)
  attr(:page, :integer, required: true)
  attr(:total, :integer, required: true)
  attr(:label, :string, required: true, doc: "What is listed, for screen readers")
  attr(:class, :string, default: "px-4 pb-2")

  def software_pager(assigns) do
    size = SoftwareData.page_size()

    assigns =
      assign(assigns,
        first: (assigns.page - 1) * size + 1,
        last: min(assigns.page * size, assigns.total),
        pages: ceil(assigns.total / size)
      )

    ~H"""
    <nav
      :if={@pages > 1}
      id={@id}
      aria-label={"Pages of #{@label}"}
      class={[
        "flex items-center justify-between gap-3 border-t border-sr-line pt-2 text-sm text-sr-muted",
        @class
      ]}
    >
      <span>
        {SoftwareSummary.delimited(@first)}–{SoftwareSummary.delimited(@last)} of {SoftwareSummary.delimited(
          @total
        )}
      </span>
      <span class="flex gap-2">
        <.page_button event={@event} list={@list} page={@page - 1} enabled={@page > 1}>
          Previous
        </.page_button>
        <.page_button event={@event} list={@list} page={@page + 1} enabled={@page < @pages}>
          Next
        </.page_button>
      </span>
    </nav>
    """
  end

  attr(:event, :string, required: true)
  attr(:list, :atom, required: true)
  attr(:page, :integer, required: true)
  attr(:enabled, :boolean, required: true)
  slot(:inner_block, required: true)

  # A button with `disabled` would lose the keyboard focus on the last page.
  defp page_button(assigns) do
    ~H"""
    <.ui_button
      type="button"
      phx-click={@enabled && @event}
      phx-value-list={@list}
      phx-value-page={@page}
      aria-disabled={to_string(not @enabled)}
      size="sm"
      variant="outline"
      class={if(not @enabled, do: "cursor-not-allowed opacity-50")}
    >
      {render_slot(@inner_block)}
    </.ui_button>
    """
  end

  def count_label(1), do: "1 vulnerability"
  def count_label(count), do: "#{SoftwareSummary.delimited(count)} vulnerabilities"

  defp severity_class(severity) when severity in ~w(critical high medium low), do: "sr-sev-#{severity}"
  defp severity_class(_unknown), do: "sr-sev-unknown"

  defp severity_label(severity) when severity in ~w(critical high medium low), do: String.capitalize(severity)
  defp severity_label(_unknown), do: "Not rated"

  defp format_epss(score), do: :erlang.float_to_binary(score * 100.0, decimals: 1) <> "%"

  defp web_address?(url), do: is_binary(url) and String.starts_with?(url, ["https://", "http://"])
end
