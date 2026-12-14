defmodule ServiceRadar.Inventory.DeviceSoftware do
  @moduledoc """
  The installed software of one device as an administrator works on it: which
  packages to update, which have no fix yet and which may be vulnerable.

  Every package is in at most one of these lists:

    * `:updates` - an update fixes at least one known vulnerability of it
    * `:no_fix` - it has known vulnerabilities, none of which has a fix yet
    * `:possible` - it may be vulnerable

  The functions do not check permissions.
  """

  import Ecto.Query

  alias ServiceRadar.Repo

  @prefix "platform"
  @lists [:updates, :no_fix, :possible]
  @severities {"unknown", "low", "medium", "high", "critical"}

  @type list_name :: :updates | :no_fix | :possible

  @type vulnerable_package :: %{
          package_ref: String.t(),
          name: String.t(),
          installed_version: String.t() | nil,
          fixed_version: String.t() | nil,
          severity: String.t(),
          exploited: boolean(),
          count: pos_integer(),
          without_fix: non_neg_integer(),
          list: list_name()
        }

  @type vulnerability :: %{
          id: String.t(),
          title: String.t() | nil,
          url: String.t() | nil,
          severity: String.t(),
          score: float() | nil,
          exploited: boolean(),
          fixed_version: String.t() | nil,
          list: list_name(),
          unconfirmed: boolean()
        }

  @doc "How many packages each list has, and how many of them are actively exploited."
  @spec counts(String.t()) :: %{list_name() => %{packages: integer(), exploited: integer()}}
  def counts(device_uid) do
    found =
      from(package in subquery(grouped(device_uid), prefix: @prefix),
        group_by: package.rank,
        select:
          {package.rank,
           %{packages: count(), exploited: filter(count(), package.exploited == true)}}
      )
      |> Repo.all()
      |> Map.new()

    for {list, rank} <- Enum.with_index(@lists), into: %{} do
      {list, Map.get(found, rank, %{packages: 0, exploited: 0})}
    end
  end

  @doc "One page of a list, the most urgent packages first."
  @spec packages(String.t(), list_name(), pos_integer(), pos_integer()) :: [vulnerable_package()]
  def packages(device_uid, list, page, page_size) do
    rank = Enum.find_index(@lists, &(&1 == list))

    from(package in subquery(grouped(device_uid), prefix: @prefix),
      where: package.rank == ^rank,
      order_by: [
        desc: package.exploited,
        desc: package.severity_rank,
        desc_nulls_last: package.score,
        desc: package.count,
        asc: package.name,
        asc: package.package_ref
      ],
      limit: ^page_size,
      offset: ^((page - 1) * page_size)
    )
    |> Repo.all()
    |> Enum.map(&present_package/1)
  end

  @doc "What is known about the given packages, by package. Others are left out."
  @spec vulnerable(String.t(), [String.t()]) :: %{String.t() => vulnerable_package()}
  def vulnerable(_device_uid, []), do: %{}

  def vulnerable(device_uid, package_refs) do
    from(package in subquery(grouped(device_uid), prefix: @prefix),
      where: package.package_ref in type(^package_refs, {:array, :binary_id})
    )
    |> Repo.all()
    |> Map.new(fn package -> {package.package_ref, present_package(package)} end)
  end

  @doc "One page of the known and possible vulnerabilities of a package, and their number."
  @spec vulnerabilities(String.t(), String.t(), pos_integer(), pos_integer()) ::
          {[vulnerability()], non_neg_integer()}
  def vulnerabilities(device_uid, package_ref, page, page_size) do
    query =
      from(finding in subquery(findings(device_uid), prefix: @prefix),
        where: finding.package_ref == type(^package_ref, :binary_id)
      )

    rows =
      from(finding in query,
        order_by: [
          desc: finding.exploited,
          asc: finding.rank,
          desc: finding.severity_rank,
          desc_nulls_last: finding.score,
          asc: finding.id
        ],
        limit: ^page_size,
        offset: ^((page - 1) * page_size)
      )
      |> Repo.all()
      |> Enum.map(fn finding ->
        %{
          id: finding.id,
          title: present(finding.title),
          url: present(finding.url),
          severity: elem(@severities, finding.severity_rank),
          score: finding.score,
          exploited: finding.exploited,
          fixed_version: finding.fixed_version,
          list: Enum.at(@lists, finding.rank),
          unconfirmed: finding.unconfirmed
        }
      end)

    {rows, Repo.aggregate(query, :count)}
  end

  @doc """
  Which of the given packages of a device have no answer: the service has not
  seen them yet or could not judge them. Takes and returns the ids of the rows.
  """
  @spec unchecked([String.t()]) :: [String.t()]
  def unchecked(ids) do
    Repo.all(
      from(package in "endpoint_inventory_packages",
        join: catalog in "endpoint_packages",
        on: catalog.id == package.endpoint_package_ref,
        left_join: link in "vulnerability_scan_checks",
        on: link.scan_ref == package.scan_ref,
        left_join: check in "vulnerability_package_checks",
        on: check.id == link.check_ref and not is_nil(check.checked_at),
        where: package.id in type(^ids, {:array, :binary_id}),
        where:
          is_nil(check.id) or
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_each(?) AS reason WHERE reason.value @> to_jsonb(?))",
              check.not_judged,
              catalog.ordinal
            ),
        select: type(package.id, :binary_id)
      ),
      prefix: @prefix
    )
  end

  @doc "Where the installed packages come from, such as `dpkg`, with their number."
  @spec sources(String.t()) :: [{String.t(), pos_integer()}]
  def sources(device_uid) do
    Repo.all(
      from(package in "endpoint_inventory_packages",
        where: package.device_uid == ^device_uid and package.current,
        group_by: package.package_manager,
        order_by: package.package_manager,
        select: {package.package_manager, count()}
      ),
      prefix: @prefix
    )
  end

  # A row per package. Number, severity and fixed versions are those of the list
  # it is in; a package to update does not show the severity of what stays open.
  defp grouped(device_uid) do
    ranked =
      from(finding in subquery(findings(device_uid)),
        windows: [package: [partition_by: finding.package_ref]],
        select_merge: %{package_rank: over(min(finding.rank), :package)}
      )

    from(finding in subquery(ranked),
      group_by: [finding.package_ref, finding.package_rank],
      select: %{
        package_ref: type(finding.package_ref, :binary_id),
        rank: finding.package_rank,
        name: max(finding.package_name),
        installed_version: max(finding.installed_version),
        count: filter(count(), finding.rank == finding.package_rank),
        without_fix: filter(count(), finding.rank == 1),
        severity_rank: filter(max(finding.severity_rank), finding.rank == finding.package_rank),
        score: filter(max(finding.score), finding.rank == finding.package_rank),
        exploited:
          coalesce(
            filter(
              fragment("bool_or(?)", finding.exploited),
              finding.rank < 2 or finding.package_rank == 2
            ),
            false
          ),
        fixed_versions:
          filter(
            fragment("array_agg(DISTINCT ?)", finding.fixed_version),
            finding.rank == 0
          )
      }
    )
  end

  defp findings(device_uid) do
    from(assessment in "endpoint_vulnerability_assessments",
      where: assessment.device_uid == ^device_uid and assessment.status == "active",
      where:
        assessment.assessment == "candidate" or
          (assessment.assessment == "confirmed" and assessment.disposition == "affected"),
      select: %{
        id: assessment.cve_id,
        package_ref: assessment.endpoint_package_ref,
        package_name: assessment.package_name,
        installed_version: assessment.installed_version,
        fixed_version: fragment("NULLIF(BTRIM(?), '')", assessment.fixed_version),
        rank:
          type(
            fragment(
              "CASE WHEN ? = 'candidate' THEN 2 WHEN NULLIF(BTRIM(?), '') IS NULL THEN 1 ELSE 0 END",
              assessment.assessment,
              assessment.fixed_version
            ),
            :integer
          ),
        severity_rank:
          type(
            fragment(
              "CASE LOWER(?) WHEN 'critical' THEN 4 WHEN 'high' THEN 3 WHEN 'medium' THEN 2 WHEN 'low' THEN 1 ELSE 0 END",
              assessment.severity
            ),
            :integer
          ),
        score: type(assessment.cvss_score, :float),
        exploited: coalesce(assessment.kev, false),
        title: fragment("? ->> 'title'", assessment.evidence),
        url: fragment("? ->> 'url'", assessment.evidence),
        unconfirmed: fragment("? ->> 'unconfirmed_since' IS NOT NULL", assessment.metadata)
      }
    )
  end

  defp present_package(package) do
    %{
      package_ref: package.package_ref,
      name: package.name,
      installed_version: package.installed_version,
      fixed_version: highest_version(package.fixed_versions || []),
      severity: elem(@severities, package.severity_rank),
      exploited: package.exploited,
      count: package.count,
      without_fix: package.without_fix,
      list: Enum.at(@lists, package.rank)
    }
  end

  defp present(text) when is_binary(text), do: if(String.trim(text) != "", do: text)
  defp present(_missing), do: nil

  # Updating to the highest of the fixed versions fixes all of them. The order of
  # dpkg and rpm: numbers by value, `~` before everything, the epoch first.
  defp highest_version([]), do: nil
  defp highest_version(versions), do: Enum.max_by(versions, &version_key/1)

  defp version_key(version) do
    {epoch, rest} =
      case Integer.parse(version) do
        {epoch, ":" <> rest} -> {epoch, rest}
        _no_epoch -> {0, version}
      end

    parts =
      ~r/\d+|~|[A-Za-z]+/
      |> Regex.scan(rest)
      |> Enum.map(fn
        ["~"] -> {0, 0}
        [<<digit, _rest::binary>> = number] when digit in ?0..?9 -> {3, String.to_integer(number)}
        [word] -> {2, word}
      end)

    {epoch, parts ++ [{1, 0}]}
  end
end
