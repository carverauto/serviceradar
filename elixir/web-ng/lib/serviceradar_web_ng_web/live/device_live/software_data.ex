defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareData do
  @moduledoc """
  What the Software tab of a device shows.

  `load/3` takes the view of the user (pages, filter and the opened package), so
  a refresh leaves the page as it is.
  """

  alias ServiceRadar.Inventory.DeviceSoftware
  alias ServiceRadar.Inventory.EndpointInventoryArtifact
  alias ServiceRadar.Inventory.EndpointInventoryPackage
  alias ServiceRadar.Inventory.EndpointInventoryScan
  alias ServiceRadar.Inventory.EndpointInventoryVulnerabilityScore
  alias ServiceRadar.Inventory.EndpointVulnerabilityAssessment
  alias ServiceRadar.VulnerabilityService
  alias ServiceRadarWebNGWeb.VulnerabilityCheckComponents

  require Logger

  @page_size 20
  @vulncheck_cvss 2
  @scored_vulnerabilities 50
  @counted_lists [:updates, :no_fix, :possible]
  @lists [:updates, :vulnerabilities, :packages]
  @openable_lists [:updates, :packages]
  @empty_page %{rows: [], total: 0, page: 1}
  @no_vulnerabilities %{total: 0, exploited: 0, exploited_without_fix: 0}
  @load_error "The software of this host could not be loaded."

  @doc "No list of the tab shows more rows than this."
  def page_size, do: @page_size

  @doc "The lists of the tab: packages to update, vulnerabilities, and all packages."
  def lists, do: @lists

  @doc "The lists whose rows open to show the vulnerabilities of a package."
  def openable_lists, do: @openable_lists

  def default_view do
    %{
      pages: Map.new(@lists, &{&1, 1}),
      filter: %{name: nil, source: nil, vulnerable: false},
      open: nil
    }
  end

  def empty do
    %{
      scan: nil,
      scans: [],
      artifacts: [],
      sources: [],
      package_count: 0,
      unchecked: 0,
      counts: Map.new(@counted_lists, &{&1, %{packages: 0, exploited: 0}}),
      vulnerability_counts: @no_vulnerabilities,
      lists: Map.new(@lists, &{&1, @empty_page}),
      details: nil,
      service: VulnerabilityCheckComponents.pending(),
      check: nil,
      has_results: false,
      risk_score: nil,
      has_inventory: false,
      error: nil
    }
  end

  def failed, do: %{empty() | error: @load_error}

  def load(scope, device_uid, view) do
    with {:ok, scans} <- read_scans(scope, device_uid),
         scan = List.first(scans),
         {:ok, artifacts} <- read_artifacts(scope, scan),
         sources = DeviceSoftware.sources(device_uid),
         package_count = sources |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
         unchecked = DeviceSoftware.unchecked_count(device_uid),
         counts = read_counts(scope, device_uid),
         service = VulnerabilityService.status(),
         check = VulnerabilityService.device_check(device_uid),
         has_results = results?(counts, service, check, package_count, unchecked),
         {:ok, packages} <- read_packages(scope, device_uid, view, has_results) do
      software = %{
        empty()
        | scan: scan,
          scans: scans,
          artifacts: artifacts,
          sources: sources,
          package_count: package_count,
          unchecked: unchecked,
          counts: counts,
          vulnerability_counts: read_vulnerability_counts(scope, device_uid),
          service: service,
          check: check,
          has_results: has_results,
          risk_score: risk_score(scope, device_uid, counts),
          has_inventory:
            scan != nil or package_count > 0 or Enum.any?(counts, fn {_list, count} -> count.packages > 0 end)
      }

      lists = %{
        updates: vulnerable_page(device_uid, :updates, counts, view),
        vulnerabilities: vulnerabilities_page(device_uid, software.vulnerability_counts, view),
        packages: packages
      }

      put_details(%{software | lists: lists}, scope, device_uid, view)
    else
      {:error, reason} ->
        Logger.warning("Failed to load the software of #{device_uid}: #{inspect(reason)}")
        failed()
    end
  end

  @doc "Reads one list again, after its page or filter changed."
  def reload_list(software, scope, device_uid, :packages, view) do
    case read_packages(scope, device_uid, view, software.has_results) do
      {:ok, page} -> software |> put_in([:lists, :packages], page) |> put_details(scope, device_uid, view)
      {:error, _reason} -> %{software | error: @load_error}
    end
  end

  def reload_list(software, scope, device_uid, :vulnerabilities, view) do
    counts = read_vulnerability_counts(scope, device_uid)

    put_in(
      %{software | vulnerability_counts: counts},
      [:lists, :vulnerabilities],
      vulnerabilities_page(device_uid, counts, view)
    )
  end

  def reload_list(software, scope, device_uid, :updates, view) do
    counts = read_counts(scope, device_uid)

    %{software | counts: counts}
    |> put_in([:lists, :updates], vulnerable_page(device_uid, :updates, counts, view))
    |> put_details(scope, device_uid, view)
  end

  @doc """
  Reads the vulnerabilities of the opened package. A package that is not on the
  shown page any more has no details. A page past the end is the last page.
  """
  def put_details(software, _scope, _device_uid, %{open: nil}), do: %{software | details: nil}

  def put_details(software, scope, device_uid, %{open: %{list: list, key: key, page: page}}) do
    row = Enum.find(software.lists[list].rows, &(row_key(list, &1) == key))

    details =
      if row do
        ref = if list == :packages, do: row.endpoint_package_ref, else: row.package_ref

        found =
          if vulnerabilities_readable?(scope),
            do: device_uid |> DeviceSoftware.vulnerabilities(ref, page, @page_size) |> with_scoring(),
            else: @empty_page

        Map.merge(%{list: list, key: key}, found)
      end

    %{software | details: details}
  end

  @doc "What names a row within its list."
  def row_key(:packages, package), do: package.id
  def row_key(_list, package), do: package.package_ref

  # A device has a current scan for each place its software was read from, the
  # newest first.
  defp read_scans(scope, device_uid) do
    EndpointInventoryScan
    |> Ash.Query.for_read(:current_by_device, %{device_uid: device_uid}, scope: scope)
    |> Ash.Query.limit(@page_size)
    |> Ash.read(scope: scope)
  end

  defp read_artifacts(_scope, nil), do: {:ok, []}

  defp read_artifacts(scope, scan) do
    EndpointInventoryArtifact
    |> Ash.Query.for_read(:by_scan, %{scan_ref: scan.id}, scope: scope)
    |> Ash.Query.limit(@page_size)
    |> Ash.read(scope: scope)
  end

  # Whether anything is known about vulnerabilities of this host. Without a
  # service, an earlier check that found nothing says nothing about today.
  defp results?(counts, service, check, package_count, unchecked) do
    Enum.any?(counts, fn {_list, count} -> count.packages > 0 end) or
      (service.state != :not_configured and check.checked_at != nil and package_count > unchecked)
  end

  defp read_packages(scope, device_uid, %{filter: filter} = view, has_results) do
    args = %{
      device_uid: device_uid,
      name: filter.name,
      package_manager: filter.source,
      vulnerable: filter.vulnerable and has_results
    }

    query = Ash.Query.for_read(EndpointInventoryPackage, :current_by_device_paged, args, scope: scope)

    with {:ok, total} <- Ash.count(query, scope: scope),
         page = existing_page(view.pages.packages, total),
         {:ok, result} <-
           Ash.read(query, scope: scope, page: [limit: @page_size, offset: (page - 1) * @page_size]) do
      {:ok, %{rows: with_vulnerabilities(result.results, scope, device_uid), total: total, page: page}}
    end
  end

  defp with_vulnerabilities(packages, scope, device_uid) do
    known =
      if vulnerabilities_readable?(scope),
        do: DeviceSoftware.vulnerable(device_uid, Enum.map(packages, & &1.endpoint_package_ref)),
        else: %{}

    unchecked = packages |> Enum.map(& &1.id) |> DeviceSoftware.unchecked()

    Enum.map(packages, fn package ->
      package
      |> Map.take([
        :id,
        :endpoint_package_ref,
        :name,
        :version,
        :architecture,
        :package_manager,
        :purl_canonical,
        :supplier,
        :license,
        :agent_id,
        :inserted_at
      ])
      |> Map.put(:vulnerable, Map.get(known, package.endpoint_package_ref))
      |> Map.put(:checked, package.id not in unchecked)
    end)
  end

  defp read_counts(scope, device_uid) do
    if vulnerabilities_readable?(scope),
      do: DeviceSoftware.counts(device_uid),
      else: empty().counts
  end

  defp read_vulnerability_counts(scope, device_uid) do
    if vulnerabilities_readable?(scope),
      do: DeviceSoftware.vulnerability_counts(device_uid),
      else: @no_vulnerabilities
  end

  defp vulnerabilities_page(_device_uid, %{total: 0}, _view), do: @empty_page

  defp vulnerabilities_page(device_uid, _counts, view) do
    device_uid
    |> DeviceSoftware.device_vulnerabilities(view.pages.vulnerabilities, @page_size)
    |> with_scoring()
  end

  # EPSS and the source of the CVSS score are not stored with a finding; they are
  # read from the held data when shown. A score from VulnCheck NVD++ is attributed
  # to VulnCheck.
  defp with_scoring(%{rows: rows} = page) do
    scoring = rows |> Enum.map(& &1.id) |> VulnerabilityService.scoring()
    %{page | rows: Enum.map(rows, &put_scoring(&1, Map.get(scoring, &1.id, %{})))}
  end

  defp put_scoring(row, scoring) do
    sources =
      if scoring[:cvss_source] == @vulncheck_cvss,
        do: Enum.uniq(row.sources ++ ["vulncheck-nvd"]),
        else: row.sources

    Map.merge(row, %{sources: sources, epss_score: scoring[:epss]})
  end

  defp vulnerable_page(device_uid, list, counts, view) do
    case counts[list].packages do
      0 ->
        @empty_page

      total ->
        page = existing_page(view.pages[list], total)
        %{rows: DeviceSoftware.packages(device_uid, list, page, @page_size), total: total, page: page}
    end
  end

  # The page that was shown may be gone after a scan or with another filter.
  defp existing_page(page, total), do: page |> min(ceil(total / @page_size)) |> max(1)

  defp vulnerabilities_readable?(scope), do: Ash.can?({EndpointVulnerabilityAssessment, :read}, scope)

  defp risk_score(_scope, _device_uid, %{updates: %{packages: 0}, no_fix: %{packages: 0}}), do: nil

  defp risk_score(scope, device_uid, _counts) do
    EndpointVulnerabilityAssessment
    |> Ash.Query.for_read(:actionable_by_device, %{device_uid: device_uid}, scope: scope)
    |> Ash.Query.limit(@scored_vulnerabilities)
    |> Ash.read!(scope: scope)
    |> Enum.map(
      &%{
        cve_id: &1.cve_id,
        cvss: &1.cvss_score,
        kev: &1.kev,
        exploit: &1.exploit_available,
        cwes: List.wrap(&1.metadata["cwes"]),
        package: &1.package_name
      }
    )
    |> EndpointInventoryVulnerabilityScore.compute()
    |> Map.fetch!(:score)
  end
end
