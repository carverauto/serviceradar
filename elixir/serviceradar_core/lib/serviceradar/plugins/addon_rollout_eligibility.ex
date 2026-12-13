defmodule ServiceRadar.Plugins.AddonRolloutEligibility do
  @moduledoc """
  Deterministic candidate selection and target classification for fleet rollouts.

  Approval remains the security boundary. This module only selects a newer
  package when its provenance is trusted, its approved capabilities stay inside
  the source ceiling, it declares no device the current package did not, and
  the target agent can run it. Semantic-version order,
  release channels, blocked candidates and agent availability are decided here;
  what counts as the same artifact, as trusted, as within the ceiling and as
  compatible with an agent is the `ServiceRadar.Plugins.RolloutArtifact`
  implementation's answer.

  Eligible candidates are ordered by `ServiceRadar.Plugins.LatestApprovedPluginPackage`,
  the one rule for "the latest approved package": semantic version, then the
  most recent approval. A Wasm owner that tracks the latest approved version
  therefore moves to the package that rule names among the eligible ones.
  """

  alias ServiceRadar.Plugins.AddonRequirements
  alias ServiceRadar.Plugins.LatestApprovedPluginPackage
  alias ServiceRadar.Plugins.RolloutArtifact

  @default_freshness_seconds 180

  @doc """
  The newest eligible candidate newer than `current` for `source`.

  Options:

    * `:blocked_candidate_ids` - candidates that already failed for the source;
    * `:selected` - the caller names the candidate itself rather than letting a
      reconcile choose it. When the implementation's
      `explicit_selection_ignores_channel?/0` is true, a selected candidate may
      be on any release channel.
    * `:device_baseline` - the package whose approved devices bound the
      candidate's, `current` by default; `:operator_selected` when an operator
      chose this approved candidate, which is itself the explicit approval of
      its devices.
  """
  @spec latest_candidate(RolloutArtifact.package(), [RolloutArtifact.package()], map(), keyword()) ::
          {:ok, RolloutArtifact.package()}
          | {:blocked, atom(), RolloutArtifact.package()}
          | :none
  def latest_candidate(current, packages, source, opts \\ []) do
    artifact = RolloutArtifact.implementation(source)
    blocked_ids = MapSet.new(Keyword.get(opts, :blocked_candidate_ids, []), &to_string/1)

    device_baseline = Keyword.get(opts, :device_baseline, current)

    any_channel? =
      Keyword.get(opts, :selected, false) and artifact.explicit_selection_ignores_channel?()

    packages
    |> Enum.filter(&artifact.same_lineage?(&1, current))
    |> Enum.filter(&newer?(&1, current))
    |> Enum.filter(&(any_channel? or channel_matches?(&1, source)))
    |> Enum.filter(&artifact.trusted_approved?/1)
    |> Enum.reject(&MapSet.member?(blocked_ids, to_string(&1.id)))
    |> LatestApprovedPluginPackage.newest_first()
    |> case do
      [] ->
        :none

      candidates ->
        case Enum.find(candidates, &within_approved_scope?(artifact, &1, device_baseline, source)) do
          nil -> {:blocked, scope_block_reason(artifact, hd(candidates), source), hd(candidates)}
          candidate -> {:ok, candidate}
        end
    end
  end

  # A candidate stays within the reviewed scope: its approved capabilities fit
  # the source ceiling and, unless an operator selected it, it declares no
  # device the baseline package declared under an approval still in force. A
  # baseline that is absent or not approved, such as one restaged by a
  # rebuild, approves no device.
  defp within_approved_scope?(artifact, candidate, device_baseline, source) do
    artifact.within_capability_ceiling?(candidate, source) and
      devices_approved?(artifact, candidate, device_baseline)
  end

  # Within the ceiling, only its devices can have refused the candidate.
  defp scope_block_reason(artifact, candidate, source) do
    if artifact.within_capability_ceiling?(candidate, source),
      do: :device_review_required,
      else: :capability_ceiling_exceeded
  end

  defp devices_approved?(_artifact, _candidate, :operator_selected), do: true

  defp devices_approved?(artifact, candidate, baseline) do
    approved_requires =
      if is_map(baseline) and artifact.trusted_approved?(baseline),
        do: Map.get(baseline, :requires),
        else: %{}

    AddonRequirements.devices_within?(Map.get(candidate, :requires), approved_requires)
  end

  @spec classify_target(RolloutArtifact.package(), map() | nil, DateTime.t(), keyword()) ::
          {:eligible | :unavailable | :incompatible | :unresolved, String.t() | nil}
  def classify_target(package, agent, now \\ DateTime.utc_now(), opts \\ [])

  def classify_target(_package, nil, _now, _opts), do: {:unresolved, "agent_not_enrolled"}

  def classify_target(package, agent, now, opts) do
    freshness_seconds =
      Keyword.get(opts, :freshness_seconds, @default_freshness_seconds)

    case RolloutArtifact.implementation(package).incompatibility(package, agent) do
      nil ->
        if agent_available?(agent, now, freshness_seconds),
          do: {:eligible, nil},
          else: {:unavailable, "agent_unavailable_or_stale"}

      reason ->
        {:incompatible, reason}
    end
  end

  @doc """
  Whether `observed` is at least `target`, by semantic version.

  Deliberately NOT a string comparison: `"0.2.7" >= "0.2.26"` is true
  lexically and false in fact, and the fleet routinely runs versions where that
  distinction decides whether a rollout is finished.

  Returns false when either side is unparseable, so an add-on that cannot report
  a usable version is never mistaken for one that has reached the target.
  """
  @spec version_at_least?(String.t() | nil, String.t() | nil) :: boolean()
  def version_at_least?(observed, target) do
    with {:ok, observed_version} <- parse_version(observed),
         {:ok, target_version} <- parse_version(target) do
      Version.compare(observed_version, target_version) in [:gt, :eq]
    else
      _ -> false
    end
  end

  @doc "Parses a reported version, tolerating surrounding whitespace and a leading `v`."
  @spec parse_version(term()) :: {:ok, Version.t()} | :error
  def parse_version(value) when is_binary(value),
    do: value |> String.trim() |> String.trim_leading("v") |> Version.parse()

  def parse_version(_), do: :error

  defp newer?(candidate, current) do
    with {:ok, candidate_version} <- parse_version(candidate.version),
         {:ok, current_version} <- parse_version(current.version) do
      Version.compare(candidate_version, current_version) == :gt
    else
      _ -> false
    end
  end

  defp channel_matches?(package, source) do
    requested = source |> value(:release_channel, "stable") |> to_string()

    case parse_version(package.version) do
      {:ok, %Version{pre: []}} -> requested == "stable"
      {:ok, %Version{pre: [channel | _]}} -> requested == to_string(channel)
      _ -> false
    end
  end

  defp agent_available?(agent, now, freshness_seconds) do
    status = value(agent, :status)
    healthy? = value(agent, :is_healthy, true) != false
    last_seen = value(agent, :last_seen_time)

    status == :connected and healthy? and fresh?(last_seen, now, freshness_seconds)
  end

  defp fresh?(%DateTime{} = observed_at, %DateTime{} = now, freshness_seconds),
    do: DateTime.diff(now, observed_at, :second) <= freshness_seconds

  defp fresh?(_, _, _), do: false

  defp value(map, key, default \\ nil)

  defp value(map, key, default) when is_map(map),
    do: Map.get(map, key, Map.get(map, to_string(key), default))

  defp value(_, _, default), do: default
end
