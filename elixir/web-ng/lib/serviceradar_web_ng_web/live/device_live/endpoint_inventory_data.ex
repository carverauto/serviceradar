defmodule ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryData do
  @moduledoc false

  alias ServiceRadar.Inventory.EndpointInventoryArtifact
  alias ServiceRadar.Inventory.EndpointInventoryPackage
  alias ServiceRadar.Inventory.EndpointInventoryScan
  alias ServiceRadar.Inventory.EndpointVulnerabilityAssessment
  alias ServiceRadar.VulnerabilityService
  alias ServiceRadarWebNGWeb.VulnerabilityCheckComponents

  require Logger

  @scan_limit 8
  @assessment_limit 50
  @default_page_size 100
  @max_page_size 500

  def default_page_size, do: @default_page_size

  def load(scope, device_uid, package_opts \\ [])

  def load(scope, device_uid, package_opts) when is_binary(device_uid) and device_uid != "" do
    with {:ok, scans} <- read_current_scans(scope, device_uid),
         latest_scan = List.first(scans),
         {:ok, package_page} <- read_current_packages(scope, device_uid, package_opts),
         {:ok, artifacts} <- read_artifacts(scope, latest_scan) do
      vulnerability_assessments = read_assessment_pages(scope, device_uid)

      stored_package_count = read_stored_package_count(scope, device_uid)

      %{
        scan: latest_scan,
        scans: scans,
        packages: package_page.packages,
        package_total: package_page.total,
        package_page: package_page.page,
        package_page_size: package_page.page_size,
        package_filters_active: package_page.filters_active,
        stored_package_count: stored_package_count,
        artifacts: artifacts,
        vulnerability_assessments: vulnerability_assessments,
        vulnerability_check: vulnerability_check(device_uid),
        error: nil,
        has_inventory:
          scans != [] or package_page.packages != [] or
            assessment_total(vulnerability_assessments) > 0
      }
    else
      {:error, reason} ->
        Logger.warning("Failed to load endpoint inventory for #{device_uid}: #{inspect(reason)}")

        Map.merge(empty(), %{
          error: "Failed to load endpoint software inventory.",
          has_inventory: true
        })
    end
  end

  def load(_scope, _device_uid, _package_opts), do: empty()

  @doc """
  Reloads only the paginated/filterable package page for a device, leaving the
  rest of the inventory snapshot untouched. Used when the user changes the
  package search filters or pages through the list.

  Returns `{:ok, page}` where `page` carries `:packages`, `:total` (matching
  rows), `:page`, `:page_size`, `:filters_active` and `:stored_package_count`
  (all current rows, unfiltered), or `:error`.
  """
  def load_packages(scope, device_uid, package_opts \\ [])

  def load_packages(scope, device_uid, package_opts) when is_binary(device_uid) and device_uid != "" do
    case read_current_packages(scope, device_uid, package_opts) do
      {:ok, page} ->
        {:ok, Map.put(page, :stored_package_count, read_stored_package_count(scope, device_uid))}

      {:error, reason} ->
        Logger.warning("Failed to load endpoint inventory packages for #{device_uid}: #{inspect(reason)}")

        :error
    end
  end

  def load_packages(_scope, _device_uid, _package_opts), do: :error

  @doc """
  Loads every persisted assessment state for one package.
  """
  def load_package_vulnerabilities(scope, device_uid, endpoint_package_ref)
      when is_binary(device_uid) and is_binary(endpoint_package_ref) do
    if device_uid == "" or endpoint_package_ref == "" do
      empty_package_assessment_details()
    else
      %{assessments: read_package_assessments(scope, device_uid, endpoint_package_ref)}
    end
  end

  def load_package_vulnerabilities(_scope, _device_uid, _endpoint_package_ref), do: empty_package_assessment_details()

  defp vulnerability_check(device_uid) do
    %{service: VulnerabilityService.status(), device: VulnerabilityService.device_check(device_uid)}
  end

  defp read_package_assessments(scope, device_uid, endpoint_package_ref) do
    evaluated_at = EndpointVulnerabilityAssessment.device_evaluated_at(device_uid)

    EndpointVulnerabilityAssessment
    |> Ash.Query.for_read(
      :by_device_and_package,
      %{device_uid: device_uid, endpoint_package_ref: endpoint_package_ref},
      scope: scope
    )
    |> Ash.read(scope: scope)
    |> case do
      {:ok, assessments} ->
        assessments
        |> Enum.map(&EndpointVulnerabilityAssessment.apply_effective_last_seen(&1, evaluated_at))
        |> with_epss()

      {:error, reason} ->
        Logger.warning(
          "Failed to load package vulnerability assessments for #{device_uid}/#{endpoint_package_ref}: #{inspect(reason)}"
        )

        []
    end
  end

  defp empty do
    %{
      scan: nil,
      scans: [],
      packages: [],
      package_total: 0,
      package_page: 1,
      package_page_size: @default_page_size,
      package_filters_active: false,
      stored_package_count: 0,
      artifacts: [],
      vulnerability_assessments: empty_assessment_pages(),
      vulnerability_check: VulnerabilityCheckComponents.pending(),
      error: nil,
      has_inventory: false
    }
  end

  defp read_current_scans(scope, device_uid) do
    EndpointInventoryScan
    |> Ash.Query.for_read(:current_by_device, %{device_uid: device_uid}, scope: scope)
    |> Ash.Query.limit(@scan_limit)
    |> Ash.read(scope: scope)
  end

  defp read_current_packages(scope, device_uid, package_opts) do
    filters = package_filters(package_opts)
    page_size = page_size(package_opts)
    page = page_number(package_opts)
    offset = (page - 1) * page_size
    args = Map.merge(%{device_uid: device_uid}, filters)

    EndpointInventoryPackage
    |> Ash.Query.for_read(:current_by_device_paged, args, scope: scope)
    |> Ash.read(scope: scope, page: [limit: page_size, offset: offset, count: true])
    |> case do
      {:ok, %Ash.Page.Offset{results: results, count: count}} ->
        {:ok,
         %{
           packages: results,
           total: count || length(results),
           page: page,
           page_size: page_size,
           filters_active: filters != %{}
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_stored_package_count(scope, device_uid) do
    EndpointInventoryPackage
    |> Ash.Query.for_read(:count_current_by_device, %{device_uid: device_uid}, scope: scope)
    |> Ash.count(scope: scope)
    |> case do
      {:ok, count} -> count
      _ -> 0
    end
  end

  defp package_filters(package_opts) do
    package_opts
    |> Keyword.get(:filters, %{})
    |> Map.take([:q, :package_manager, :version, :purl, :cpe])
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      case clean(value) do
        nil -> acc
        cleaned -> Map.put(acc, key, cleaned)
      end
    end)
  end

  defp page_size(package_opts) do
    package_opts
    |> Keyword.get(:page_size, @default_page_size)
    |> clamp(1, @max_page_size, @default_page_size)
  end

  defp page_number(package_opts) do
    package_opts
    |> Keyword.get(:page, 1)
    |> clamp(1, nil, 1)
  end

  defp clamp(value, min, max, _default) when is_integer(value) do
    cond do
      value < min -> min
      is_integer(max) and value > max -> max
      true -> value
    end
  end

  defp clamp(_value, _min, _max, default), do: default

  defp clean(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp clean(_value), do: nil

  @doc false
  def empty_assessment_pages do
    %{
      confirmed: empty_assessment_page(),
      candidates: empty_assessment_page(),
      history: empty_assessment_page()
    }
  end

  defp empty_package_assessment_details, do: %{assessments: []}

  defp read_assessment_pages(scope, device_uid) do
    evaluated_at = EndpointVulnerabilityAssessment.device_evaluated_at(device_uid)

    %{
      confirmed: read_assessment_page(scope, device_uid, :actionable_by_device, evaluated_at),
      candidates: read_assessment_page(scope, device_uid, :candidates_by_device, evaluated_at),
      history: read_assessment_page(scope, device_uid, :history_by_device, evaluated_at)
    }
  end

  defp read_assessment_page(scope, device_uid, action, evaluated_at) do
    query = Ash.Query.for_read(EndpointVulnerabilityAssessment, action, %{device_uid: device_uid}, scope: scope)

    with {:ok, total} <- Ash.count(query, scope: scope),
         {:ok, rows} <- query |> Ash.Query.limit(@assessment_limit) |> Ash.read(scope: scope) do
      rows =
        rows
        |> Enum.map(&EndpointVulnerabilityAssessment.apply_effective_last_seen(&1, evaluated_at))
        |> with_epss()

      %{
        rows: rows,
        total: total,
        limit: @assessment_limit,
        truncated?: total > length(rows)
      }
    else
      {:error, reason} ->
        Logger.warning("Failed to load endpoint vulnerability assessment #{action} for #{device_uid}: #{inspect(reason)}")

        empty_assessment_page()
    end
  end

  # EPSS is not stored with an assessment; it is read from the held data when shown.
  defp with_epss(assessments) do
    scores = assessments |> Enum.map(& &1.cve_id) |> VulnerabilityService.epss()
    Enum.map(assessments, &Map.put(&1, :epss_score, Map.get(scores, &1.cve_id)))
  end

  defp empty_assessment_page do
    %{rows: [], total: 0, limit: @assessment_limit, truncated?: false}
  end

  defp assessment_total(pages) do
    pages
    |> Map.values()
    |> Enum.sum_by(&(field(&1, :total) || 0))
  end

  defp read_artifacts(_scope, nil), do: {:ok, []}

  defp read_artifacts(scope, scan) do
    EndpointInventoryArtifact
    |> Ash.Query.for_read(:by_scan, %{scan_ref: scan.id}, scope: scope)
    |> Ash.Query.limit(12)
    |> Ash.read(scope: scope)
  end

  defp field(nil, _key), do: nil

  defp field(%{} = row, key) do
    cond do
      Map.has_key?(row, key) -> Map.get(row, key)
      Map.has_key?(row, to_string(key)) -> Map.get(row, to_string(key))
      true -> nil
    end
  end

  defp field(_row, _key), do: nil
end
