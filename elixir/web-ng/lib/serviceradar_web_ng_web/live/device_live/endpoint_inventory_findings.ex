defmodule ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryFindings do
  @moduledoc """
  Builds the Software UI's one-row-per-assessment presentation contract.

  Persisted assessments own applicability, lifecycle, authority, package
  identity, and fixed-version decisions.
  """

  alias ServiceRadar.Inventory.EndpointVulnerabilityAssessment

  @priority_fields ~w(kev exploit_available due_date ransomware_use epss_score title description sources)

  @doc "Build one finding per persisted assessment."
  @spec group(list()) :: [map()]
  def group(assessments) when is_list(assessments) do
    assessments
    |> Enum.uniq_by(&finding_key/1)
    |> Enum.map(&compose/1)
    |> Enum.sort_by(&sort_tuple/1)
  end

  def group(_assessments), do: []

  @doc "Partition assessment findings into actionable, candidate, and historical sections."
  @spec partition(list()) :: %{confirmed: list(), candidates: list(), history: list()}
  def partition(assessments) do
    assessments
    |> group()
    |> Enum.group_by(&section/1)
    |> then(fn grouped ->
      %{
        confirmed: Map.get(grouped, :confirmed, []),
        candidates: Map.get(grouped, :candidates, []),
        history: Map.get(grouped, :history, [])
      }
    end)
  end

  defp finding_key(assessment) do
    field(assessment, :id) ||
      {field(assessment, :endpoint_package_ref), field(assessment, :cve_id)}
  end

  defp section(finding) do
    cond do
      EndpointVulnerabilityAssessment.actionable?(finding) -> :confirmed
      field(finding, :status) == "resolved" -> :history
      field(finding, :assessment) == "candidate" -> :candidates
      field(finding, :disposition) in ["fixed", "not_affected"] -> :history
      true -> :candidates
    end
  end

  defp compose(assessment) do
    priority = priority_map(assessment)
    evidence = field(assessment, :evidence) || %{}
    title = field(evidence, :title) || priority_value(priority, "title")
    description = priority_value(priority, "description")

    %{
      id: field(assessment, :id),
      cve_id: field(assessment, :cve_id),
      advisory_id: field(assessment, :advisory_id),
      status: field(assessment, :status),
      assessment: field(assessment, :assessment),
      disposition: field(assessment, :disposition),
      state_label: state_label(assessment),
      authority: field(assessment, :authority),
      applicability_reason: field(assessment, :applicability_reason),
      authority_generation: field(assessment, :authority_generation),
      authority_as_of: field(assessment, :authority_as_of),
      freshness: field(assessment, :freshness),
      provider: field(assessment, :provider),
      feed_key: field(assessment, :feed_key),
      package_type: field(assessment, :package_type),
      package_manager: field(assessment, :package_manager),
      ecosystem: field(assessment, :ecosystem),
      package_namespace: field(assessment, :package_namespace),
      package_release: field(assessment, :package_release),
      package_name: field(assessment, :package_name),
      package_purl: field(assessment, :package_purl),
      endpoint_package_ref: field(assessment, :endpoint_package_ref),
      installed_version: field(assessment, :installed_version),
      source_package: field(assessment, :source_package),
      source_version: field(assessment, :source_version),
      binary_package: field(assessment, :binary_package),
      architecture: field(assessment, :architecture),
      version_scheme: field(assessment, :version_scheme),
      fixed_version: field(assessment, :fixed_version),
      severity: field(assessment, :severity),
      cvss_score: field(assessment, :cvss_score),
      cvss_vector: field(assessment, :cvss_vector),
      kev: truthy?(field(assessment, :kev)) or priority_flag(priority, "kev"),
      exploit_available: truthy?(field(assessment, :exploit_available)) or priority_flag(priority, "exploit_available"),
      description: description,
      title: title,
      due_date: priority_value(priority, "due_date"),
      epss_score: field(assessment, :epss_score) || priority_value(priority, "epss_score"),
      origin_unknown: truthy?(field(evidence, :origin_unknown)),
      ransomware_use: priority_value(priority, "ransomware_use"),
      evidence: evidence,
      metadata: field(assessment, :metadata) || %{},
      unknown_terms: unknown_terms(assessment),
      transition_reason: field(assessment, :transition_reason),
      first_seen_at: field(assessment, :first_seen_at),
      last_seen_at:
        EndpointVulnerabilityAssessment.effective_last_seen_at(
          assessment,
          field(assessment, :evaluated_at)
        ),
      resolved_at: field(assessment, :resolved_at),
      advisory: %{
        cve_id: field(assessment, :cve_id),
        title: title,
        description: description,
        references: evidence |> field(:url) |> List.wrap()
      },
      sources: sources(assessment),
      cwes: cwes(assessment)
    }
  end

  defp priority_map(match) do
    metadata = field(match, :metadata) || %{}

    case field(metadata, :priority) do
      %{} = priority -> stringify_keys(priority)
      _ -> metadata |> stringify_keys() |> Map.take(@priority_fields)
    end
  end

  defp sources(assessment) do
    source = %{provider: field(assessment, :provider), feed_key: field(assessment, :feed_key)}
    if blank?(source.provider) and blank?(source.feed_key), do: [], else: [source]
  end

  defp priority_value(priority, key) do
    Map.get(priority, key)
  end

  defp priority_flag(priority, key), do: truthy?(priority_value(priority, key))

  defp sort_tuple(finding) do
    kev_rank = if finding.kev, do: 0, else: 1
    cvss = finding.cvss_score || 0.0
    cve = finding.cve_id || finding.advisory_id || ""
    {kev_rank, -cvss, cve}
  end

  defp state_label(assessment) do
    cond do
      EndpointVulnerabilityAssessment.actionable?(assessment) -> "Confirmed affected"
      field(assessment, :status) == "resolved" -> "Resolved · #{humanize(field(assessment, :disposition))}"
      field(assessment, :assessment) == "candidate" -> "Unverified candidate"
      true -> "Needs review"
    end
  end

  defp unknown_terms(assessment) do
    assessment
    |> field(:evidence)
    |> field(:matches)
    |> List.wrap()
    |> Enum.flat_map(fn match ->
      match
      |> field(:nvd_applicability)
      |> field(:unknown_terms)
      |> List.wrap()
    end)
  end

  defp stringify_keys(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end

  defp humanize(nil), do: "unknown"
  defp humanize(value), do: value |> to_string() |> String.replace("_", " ")

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp cwes(assessment) do
    assessment
    |> field(:metadata)
    |> field(:cwes)
    |> List.wrap()
    |> Enum.map(&normalize_cwe/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_cwe(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.upcase()
    if String.starts_with?(trimmed, "CWE-"), do: trimmed
  end

  defp normalize_cwe(_value), do: nil

  defp field(nil, _key), do: nil

  defp field(%{} = map, key) when is_atom(key) do
    Map.get(map, key, Map.get(map, Atom.to_string(key)))
  end

  defp field(_map, _key), do: nil

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(_value), do: false
end
