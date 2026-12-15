defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwarePackageComponents do
  @moduledoc "The installed packages of a device, with search and filters."

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.SoftwareListComponents

  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareSummary

  attr(:software, :map, required: true)
  attr(:filter, :map, required: true)
  attr(:timezone, :string, required: true)

  def package_list(assigns) do
    assigns =
      assign(assigns,
        page: assigns.software.lists.packages,
        details: assigns.software.details,
        filtered?: assigns.filter != %{name: nil, source: nil, vulnerable: false},
        form:
          to_form(
            %{
              "name" => assigns.filter.name,
              "source" => assigns.filter.source,
              "vulnerable" => assigns.filter.vulnerable
            },
            as: :software_filter
          )
      )

    ~H"""
    <section
      id="software-packages"
      aria-labelledby="software-packages-title"
      class="rounded-sr-surface border border-sr-line bg-sr-surface"
    >
      <div class="flex items-center gap-2 px-4 pt-3">
        <h3 id="software-packages-title" class="text-sm font-semibold text-sr-ink">
          Installed packages
        </h3>
        <.ui_badge size="sm" variant="ghost">
          <span id="software-packages-count" role="status">
            {if @filtered?,
              do:
                "#{SoftwareSummary.delimited(@page.total)} of #{SoftwareSummary.delimited(@software.package_count)}",
              else: SoftwareSummary.delimited(@software.package_count)}
          </span>
        </.ui_badge>
      </div>

      <.form
        for={@form}
        id="software-filter"
        phx-change="software_filter"
        phx-submit="software_filter"
        class={[
          "grid gap-3 px-4 py-3 sm:items-end",
          if(@software.has_results,
            do: "sm:grid-cols-[minmax(0,2fr)_minmax(0,1fr)_auto]",
            else: "sm:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]"
          )
        ]}
      >
        <.input
          field={@form[:name]}
          type="search"
          label="Package name"
          placeholder="Search by name"
          autocomplete="off"
          phx-debounce="300"
        />
        <.input
          field={@form[:source]}
          type="select"
          label="Source"
          prompt="All sources"
          options={
            for {source, count} <- @software.sources,
                do: {"#{source} (#{SoftwareSummary.delimited(count)})", source}
          }
        />
        <.input
          :if={@software.has_results}
          field={@form[:vulnerable]}
          type="checkbox"
          label="Has vulnerabilities"
          wrapper_class="sm:mb-0.5"
        />
      </.form>

      <p
        :if={@page.total == 0}
        id="software-packages-empty"
        class="border-t border-sr-line px-4 py-6 text-center text-sm text-sr-muted"
      >
        No package matches this search.
      </p>

      <div
        :if={@page.total > 0}
        aria-hidden="true"
        class={[
          "hidden gap-x-4 border-t border-sr-line bg-sr-subtle/60 py-2 pl-4 pr-11 text-xs font-semibold text-sr-muted md:grid",
          columns(@software)
        ]}
      >
        <span>Package</span>
        <span>Version</span>
        <span>Source</span>
        <span :if={@software.has_results}>Vulnerabilities</span>
      </div>
      <ul :if={@page.total > 0} class="border-t border-sr-line">
        <.software_row
          :for={package <- @page.rows}
          list={:packages}
          row={package}
          details={@details}
          columns={columns(@software)}
        >
          <span class="break-words font-medium">{package.name}</span>
          <span class="break-all font-mono text-xs">
            <span class="sr-only">{" — "}</span>{package.version || "Version unknown"}
          </span>
          <span class="hidden text-sr-muted md:inline">
            <span class="sr-only">{" — "}</span>{package.package_manager}
          </span>
          <span :if={package.vulnerable} class="flex flex-wrap items-center gap-2">
            <span class="sr-only">{" — "}</span>
            <.package_vulnerabilities vulnerable={package.vulnerable} />
          </span>
          <span
            :if={@software.has_results and is_nil(package.vulnerable) and not package.checked}
            class="text-sr-muted"
          >
            <span class="sr-only">{" — "}</span>Not checked
          </span>
          <:opened>
            <.package_details package={package} timezone={@timezone} />
            <.vulnerability_list details={@details} />
          </:opened>
        </.software_row>
      </ul>
      <.software_pager
        id="software-packages-pager"
        list={:packages}
        page={@page.page}
        total={@page.total}
        label="installed packages"
      />
    </section>
    """
  end

  # Without any result, an empty column would look like software without
  # vulnerabilities.
  defp columns(%{has_results: true}), do: "md:grid-cols-[minmax(0,1.5fr)_minmax(0,1.5fr)_minmax(0,0.6fr)_minmax(0,1.2fr)]"
  defp columns(_software), do: "md:grid-cols-[minmax(0,1.5fr)_minmax(0,1.5fr)_minmax(0,0.6fr)]"

  attr(:vulnerable, :map, required: true)

  defp package_vulnerabilities(%{vulnerable: %{list: :possible}} = assigns) do
    ~H"""
    <span class="text-sr-muted">Possibly vulnerable</span>
    """
  end

  defp package_vulnerabilities(assigns) do
    ~H"""
    <.severity severity={@vulnerable.severity} />
    <span class="text-sr-muted">
      <span class="sr-only">{" — "}</span>{if @vulnerable.list == :updates,
        do: "Update available",
        else: "No fix yet"}
    </span>
    """
  end

  attr(:package, :map, required: true)
  attr(:timezone, :string, required: true)

  defp package_details(assigns) do
    ~H"""
    <dl class="grid gap-x-6 gap-y-2 text-sm sm:grid-cols-[auto_minmax(0,1fr)]">
      <.fact label="Source" value={@package.package_manager} />
      <.fact label="Architecture" value={@package.architecture} />
      <.fact label="Supplier" value={@package.supplier} />
      <.fact label="License" value={@package.license} />
      <.fact label="Package URL" value={@package.purl_canonical} />
      <dt class="text-sr-muted">Seen since</dt>
      <dd>
        <.user_time
          id={"software-package-#{@package.id}-seen"}
          value={@package.inserted_at}
          timezone={@timezone}
          style={:full}
        />
      </dd>
    </dl>
    <p
      :if={
        @package.name == "serviceradar-agent" and @package.package_manager in ["dpkg", "deb", "rpm"]
      }
      class="text-sm text-sr-muted"
    >
      The agent updates itself, so its running version can be newer than this package.
      <.link
        navigate={~p"/agents/#{@package.agent_id}"}
        class="font-medium text-sr-brand underline"
      >
        Show the running version
      </.link>
    </p>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, default: nil)

  defp fact(assigns) do
    ~H"""
    <dt :if={@value not in [nil, ""]} class="text-sr-muted">{@label}</dt>
    <dd :if={@value not in [nil, ""]} class="break-all text-sr-ink">{@value}</dd>
    """
  end
end
