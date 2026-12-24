defmodule ServiceRadar.Plugins.WasmPluginRolloutArtifact do
  @moduledoc """
  Wasm plugin implementation of `ServiceRadar.Plugins.RolloutArtifact`.

  A source is a manual `PluginAssignment` or a `PluginTargetPolicy`, and its
  members are the enabled assignments it owns: the manual assignment itself, or
  the assignments the policy materialized. Credential-rule owners are not
  rollout sources. `ServiceRadar.Credentials.PluginAssignmentMaterializer`
  reconciles their `source: :policy` assignments separately.

  ## Automatic rollouts

  Unless automatic rollouts are turned off (`automatic_rollouts_enabled?/0`),
  `managed_sources/1` returns every enabled owner whose `update_policy` is
  `:track_latest_approved` and whose stable package is behind the newest
  eligible package of its plugin. The periodic reconcile
  (`ServiceRadar.Plugins.AddonRolloutWorker`) starts a `:track_latest` rollout
  for each owner with eligible targets, regardless of how the package was
  approved. The coordinator checks each agent against the selected candidate
  using `incompatibility/2`. Pinned owners are never returned.

  The newest eligible package is an approved package of the same plugin that
  is a stable release, ordered by `ServiceRadar.Plugins.LatestApprovedPluginPackage`
  (see `AddonRolloutEligibility.latest_candidate/4`). A prerelease reaches an
  owner only when a caller selects it for an explicit `start/3`
  (`explicit_selection_ignores_channel?/0`).

  The reconcile is level-triggered and so idempotent: an owner with an active
  rollout starts no second one, and a completed rollout leaves the owner on the
  candidate, no longer behind. An owner whose rollout is still running when a
  newer package is approved finishes that rollout first and moves on to the
  newer package on a later pass; a paused one is superseded by the newer
  package (`newer_candidate_approved`), as for add-ons.

  ## Overrides and promotion

  The candidate reaches an agent as a per-assignment override
  (`rollout_plugin_package_id`), which config delivery reads as the effective
  package (`PluginAssignment.effective_package_id/1`). The stable
  `plugin_package_id` that owners and reconcilers write is never changed during
  a rollout. Promotion moves the stable package to the candidate and drops the
  override in the same write: on the manual assignment, or on the target policy
  and every enabled assignment it owns, in one transaction.

  ## Health gate

  Evidence is the plugin results the agent pushed for the target's assignment
  after the override, as stored in `service_status`, read only through the
  host-stamped provenance (`ServiceRadar.Observability.PluginResultProvenance`).
  Results without provenance, or stamped for another package, say nothing about
  the candidate: an agent can still flush results of the previous package after
  it acknowledged the candidate config.

    * **Verified.** The latest result stamped with the candidate package has the
      candidate's content hash and a determinate status (`OK`, `WARNING` or
      `CRITICAL`: the plugin ran and judged its target). The target records
      `candidate_health_verified`.
    * **Failed.** The latest result stamped with the candidate package has a
      problem the previous package did not already have, or carries another
      module's hash. A problem is an `UNKNOWN` status (the plugin, or the host
      running it, could not complete the run) or a failed downstream ingest.
    * **Unchanged.** The latest result has only problems the previous package
      already had: a plugin nobody configured reports `UNKNOWN` on every
      version, and that must not keep it from updating. The target passes the
      soak with the reason code `unhealthy_before_update`, which never counts as
      verified. What the previous package had is decided from the results
      stamped with it and received in the day before the override, by the same
      provenance rules. While its newest such result is not settled yet, a
      candidate problem waits for it to settle instead of failing. A previous
      package that was healthy, or left no such result, had no problem.
    * **No version evidence.** The agent pushed no stamped result for the
      assignment since the override: it predates provenance, or the plugin only
      runs actions and ingests no result for them. The rollout's snapshotted
      `on_no_evidence` policy decides:
      `pass_after_soak` (the default) passes the target after the soak with the
      reason code `no_version_evidence`, which never counts as verified;
      `fail` lets the target time out. An agent that does stamp its results but
      only ever for the previous package has not loaded the candidate, so it
      gets no such pass.

  Evidence is classified per observation, not per row. The ingestor stores a
  downstream-ingest outcome as a separate row keyed by the reported row's
  observation timestamp and payload digest, and the latest such row decides the
  observation wherever it sorts: a failure fails it, a later recovery restores
  it. Freshness and order are the reported row's server receipt time.

  The ingestor writes that row only when downstream ingest failed, or recovered
  from a failure; an ordinary success leaves none. It runs the handlers
  synchronously right after the reported row commits, so a failure row lands
  within seconds of it. An observation without a downstream row therefore
  counts as ingested only once its reported row was received at least
  60 seconds before the evidence was read; a younger one is pending. Pending
  observations are passed over when choosing the deciding one, so the newest
  observation that is failed or settled decides; a plugin reporting more often
  than the settle period is still judged by its settled results. A failure
  (a failure row, `UNKNOWN`, another module's hash) counts at once, whatever its
  age. A pending observation is still stamped evidence, so it never lets the
  target pass as `no_version_evidence`. The read keeps the newest 20 results,
  which reaches past the settle period down to a 10 second reporting interval.

  An action-only plugin that ingests its action results is verified through
  those stamped results. A completed action command is no evidence: nothing
  records which package the agent ran it with.

  A failed evidence read is not an empty one: the targets it covers neither
  pass, fail, recover nor converge, so they wait and eventually time out. That
  includes the read of the previous package's results.

  Rollouts that failed before the previous package's results were compared may
  have blamed the candidate for a problem it did not cause. A rollout records the
  comparison in its policy snapshot (`health_baseline`), and an unhealthy
  candidate stays blocked for its owner only by a rollout that has it
  (`failure_blocks_candidate?/1`). A candidate blocked without it is so tried
  once more, by a rollout that does.

  A failed target rolls the whole rollout back (`rolls_back_on_failure?/1`), and
  `tolerated_failures` is fixed at 0: turning a tolerated failure into a manual
  pin, as add-on profiles do, would conflict with policy reconcilers adopting
  and disabling manual duplicates.

  "Converged" means desired state: every in-scope assignment's stable package
  is at least the candidate.
  """

  @behaviour ServiceRadar.Plugins.RolloutArtifact

  alias ServiceRadar.Observability.PluginResultProvenance
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutEligibility, as: Eligibility
  alias ServiceRadar.Plugins.AddonRolloutPolicy
  alias ServiceRadar.Plugins.AddonRolloutTarget
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadar.Plugins.RolloutArtifact
  alias ServiceRadar.Repo

  require Ash.Expr
  require Ash.Query
  require Logger

  @verified_reason "candidate_health_verified"
  @no_evidence_reason "no_version_evidence"
  @unchanged_reason "unhealthy_before_update"
  @unhealthy_reason "candidate_reported_unhealthy"
  @health_baseline "previous_package"
  @default_on_no_evidence "pass_after_soak"
  @on_no_evidence_values [@default_on_no_evidence, "fail"]
  @determinate_statuses ["OK", "WARNING", "CRITICAL"]

  # Bounds the evidence read to the newest stamped results per target.
  @evidence_rows_per_target 20

  # How long after its reported row an observation without a downstream-ingest
  # row is taken as ingested: well past the handlers that run right after it.
  @handler_settle_seconds 60

  # How far before the override the previous package's results still say how it
  # was doing when the update started.
  @baseline_window_seconds 86_400

  # How far from its observation's timestamp the ingestor writes a downstream
  # ingest marker, with room to spare.
  @downstream_marker_window_seconds 1

  @reported_marker_key "_serviceradar_plugin_result"

  @impl true
  def artifact_kind, do: :wasm_plugin

  # Sources and their stable package.

  @automatic_rollouts_env "SERVICERADAR_WASM_PLUGIN_AUTOMATIC_ROLLOUTS"

  @impl true
  def managed_sources(actor) do
    if automatic_rollouts_enabled?() do
      with {:ok, packages} <- list_packages(actor),
           {:ok, assignments} <- tracking_assignments(actor),
           {:ok, policies} <- tracking_policies(actor) do
        package_by_id = Map.new(packages, &{to_string(&1.id), &1})
        packages_by_plugin = Enum.group_by(packages, & &1.plugin_id)

        {:ok,
         Enum.filter(
           assignments ++ policies,
           &behind_latest?(&1, package_by_id, packages_by_plugin)
         )}
      end
    else
      {:ok, []}
    end
  end

  @doc """
  Whether the reconcile starts rollouts for owners that track the latest
  approved package.

  Automatic rollouts are on by default. The `#{@automatic_rollouts_env}`
  environment variable
  (chart value `core.wasmPluginAutomaticRollouts`) overrides the
  `:wasm_plugin_automatic_rollouts` application setting, and only an explicit
  `false` setting turns them off. Rollouts an operator starts run either way.
  """
  @spec automatic_rollouts_enabled?() :: boolean()
  def automatic_rollouts_enabled? do
    case System.get_env(@automatic_rollouts_env) do
      nil ->
        Application.get_env(:serviceradar_core, :wasm_plugin_automatic_rollouts, true) != false

      value ->
        String.downcase(String.trim(value)) in ["1", "true", "yes", "on"]
    end
  end

  # Manual assignments that track the latest approved package. Rows a target
  # policy or a credential rule materialized are `source: :policy` and follow
  # their owner; credential-rule owners join in step F.
  defp tracking_assignments(actor) do
    PluginAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      source == :manual and enabled == true and update_policy == :track_latest_approved
    )
    |> Ash.read(actor: actor)
  end

  defp tracking_policies(actor) do
    PluginTargetPolicy
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(enabled == true and update_policy == :track_latest_approved)
    |> Ash.read(actor: actor)
  end

  # Whether the reconcile would choose a candidate for the owner. An owner whose
  # stable package is no longer approved has no current package to move from,
  # which the reconcile skips too.
  defp behind_latest?(owner, package_by_id, packages_by_plugin) do
    case Map.get(package_by_id, to_string(owner.plugin_package_id)) do
      %PluginPackage{plugin_id: plugin_id} = current ->
        match?(
          {:ok, _candidate},
          Eligibility.latest_candidate(current, Map.get(packages_by_plugin, plugin_id, []), owner)
        )

      nil ->
        false
    end
  end

  @impl true
  def restore_managed_sources(_packages, _actor), do: {:ok, 0}

  @impl true
  def lock_tracking_source(%resource{id: id}, actor)
      when resource in [PluginAssignment, PluginTargetPolicy] do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock("FOR SHARE")
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, source} when not is_nil(source) ->
        if tracking_source?(source), do: :ok, else: {:error, :source_not_tracking}

      {:ok, nil} ->
        {:error, :source_not_tracking}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp tracking_source?(%PluginAssignment{source: source}) when source != :manual, do: false

  defp tracking_source?(source) do
    source.enabled == true and source.update_policy == :track_latest_approved
  end

  @impl true
  def source_type(%PluginAssignment{}), do: :assignment
  def source_type(%PluginTargetPolicy{}), do: :target_policy

  @impl true
  def source_for_rollout(%AddonRollout{source_type: :assignment, source_id: id}, actor),
    do: get_by_id(PluginAssignment, id, actor)

  def source_for_rollout(%AddonRollout{source_type: :target_policy, source_id: id}, actor),
    do: get_by_id(PluginTargetPolicy, id, actor)

  @impl true
  def stable_package_id(source), do: source.plugin_package_id

  # Owners carry no rollout controls; a rollout gets them from start/3's
  # `:policy` option, or the defaults.
  @impl true
  def rollout_policy(_source), do: nil

  @impl true
  def normalize_policy(policy) do
    policy
    |> AddonRolloutPolicy.normalize()
    |> Map.put("tolerated_failures", 0)
    |> Map.put("on_no_evidence", on_no_evidence(policy))
    |> Map.put("health_baseline", @health_baseline)
  end

  # Packages.

  @impl true
  def list_packages(actor) do
    PluginPackage
    |> Ash.Query.for_read(:approved)
    |> Ash.read(actor: actor)
  end

  @impl true
  def get_package(id, actor), do: get_by_id(PluginPackage, id, actor)

  @impl true
  def packages_by_id(ids, actor) do
    PluginPackage
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(actor: actor)
  end

  @impl true
  def artifact_id(%PluginPackage{plugin_id: plugin_id}), do: plugin_id

  @impl true
  def package_attrs(previous, candidate),
    do: %{previous_plugin_package_id: previous.id, candidate_plugin_package_id: candidate.id}

  @impl true
  def previous_package_id(rollout_or_target), do: rollout_or_target.previous_plugin_package_id

  @impl true
  def candidate_package_id(rollout_or_target), do: rollout_or_target.candidate_plugin_package_id

  # Candidate eligibility: an approved, newer package of the same plugin.
  # Approval is the trust decision for every package origin, and the approved
  # grant is the capability boundary, so there is no separate ceiling.

  @impl true
  def same_lineage?(%PluginPackage{plugin_id: plugin_id}, %PluginPackage{plugin_id: plugin_id}),
    do: true

  def same_lineage?(_candidate, _current), do: false

  # Wasm owners subscribe to no release channel. Automatic tracking takes
  # stable releases only, and a prerelease reaches an owner only when a caller
  # selects it (design Decision 2).
  @impl true
  def explicit_selection_ignores_channel?, do: true

  @impl true
  def trusted_approved?(%PluginPackage{status: status}), do: status == :approved

  @impl true
  def lock_candidate(%PluginPackage{id: id}, actor) do
    PluginPackage
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock("FOR SHARE")
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %PluginPackage{} = package} ->
        if trusted_approved?(package), do: :ok, else: {:error, :candidate_not_eligible}

      {:ok, nil} ->
        {:error, :candidate_not_eligible}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def within_capability_ceiling?(_package, _source), do: true

  @impl true
  def incompatibility(%PluginPackage{} = package, agent) do
    agent_capabilities = Map.get(agent, :capabilities) || Map.get(agent, "capabilities") || []

    case PluginPackage.missing_agent_capabilities(package, agent_capabilities) do
      [] -> nil
      _missing -> "missing_required_agent_capability"
    end
  end

  def incompatibility(_package, _agent), do: nil

  # Target materialization.

  @impl true
  def source_members(%PluginAssignment{source: :manual, enabled: true} = assignment, _actor),
    do: {:ok, [assignment]}

  # A policy-materialized row follows its owner; rolling it out alone would be
  # undone by the owner's next reconcile.
  def source_members(%PluginAssignment{source: :manual}, _actor),
    do: {:error, :assignment_disabled}

  def source_members(%PluginAssignment{}, _actor), do: {:error, :assignment_owned_by_policy}

  def source_members(%PluginTargetPolicy{enabled: true} = policy, actor),
    do: policy_members(policy, actor)

  def source_members(%PluginTargetPolicy{}, _actor), do: {:error, :target_policy_disabled}

  # The one-enabled-assignment-per-agent-and-plugin index keeps a manual row and
  # a policy row from both running a plugin on one agent, so no member is
  # outranked.
  @impl true
  def overridden_members(_source, _members, _actor), do: {:ok, MapSet.new()}

  @impl true
  def target_attrs(%PluginAssignment{} = assignment, previous) do
    %{
      plugin_assignment_id: assignment.id,
      partition_id: assignment.partition_id,
      agent_uid: assignment.agent_uid,
      addon_id: assignment.plugin_id,
      previous_plugin_package_id: assignment.plugin_package_id || previous.id,
      previous_params: assignment.params || %{}
    }
  end

  @impl true
  def member_id(%AddonRolloutTarget{plugin_assignment_id: assignment_id}), do: assignment_id

  @impl true
  def lock_members(rollout, targets, actor) do
    ids = targets |> Enum.map(& &1.plugin_assignment_id) |> Enum.reject(&is_nil/1)

    with :ok <- lock_owner(rollout, actor) do
      PluginAssignment
      |> Ash.Query.for_read(:read)
      |> filter_members(rollout, ids)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.lock("FOR UPDATE")
      |> Ash.read(actor: actor)
      |> locked()
    end
  end

  defp lock_owner(%AddonRollout{source_type: :target_policy, source_id: owner_id}, actor) do
    PluginTargetPolicy
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^owner_id)
    |> Ash.Query.lock("FOR UPDATE")
    |> Ash.read(actor: actor)
    |> locked()
  end

  defp lock_owner(_rollout, _actor), do: :ok

  defp filter_members(query, %AddonRollout{source_type: :target_policy} = rollout, ids) do
    owner_id = to_string(rollout.source_id)
    Ash.Query.filter(query, id in ^ids or (source == :policy and policy_id == ^owner_id))
  end

  defp filter_members(query, %AddonRollout{source_id: source_id}, ids),
    do: Ash.Query.filter(query, id in ^[source_id | ids])

  defp locked({:ok, _rows}), do: :ok
  defp locked({:error, reason}), do: {:error, reason}

  # Overrides and promotion.

  @impl true
  def apply_override(target, rollout, now, actor) do
    with {:ok, assignment} <- lock_assignment(target.plugin_assignment_id, actor),
         :ok <- require_enabled(assignment) do
      assignment
      |> Ash.Changeset.for_update(
        :apply_rollout_override,
        %{
          rollout_plugin_package_id: target.candidate_plugin_package_id,
          rollout_id: rollout.id,
          rollout_started_at: now
        },
        actor: actor
      )
      |> Ash.update(actor: actor, authorize?: true, return_notifications?: true)
      |> case do
        {:ok, _assignment, notifications} -> {:ok, notifications}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @impl true
  def clear_override(%AddonRolloutTarget{plugin_assignment_id: nil}, _actor), do: {:ok, []}

  # An assignment that no longer carries this rollout's override needs no write.
  # The UPDATE itself requires the override to still belong to this rollout, so
  # an override another rollout has put on the assignment since is left alone.
  def clear_override(target, actor) do
    owner = target.rollout_id

    case get_by_id(PluginAssignment, target.plugin_assignment_id, actor) do
      {:ok, %PluginAssignment{rollout_id: ^owner} = assignment} ->
        assignment
        |> Ash.Changeset.for_update(:clear_rollout_override, cleared_override(), actor: actor)
        |> Ash.Changeset.filter(Ash.Expr.expr(rollout_id == ^owner))
        |> Ash.update(actor: actor, authorize?: true, return_notifications?: true)
        |> case do
          {:ok, _assignment, notifications} -> {:ok, notifications}
          {:error, error} -> stale_as_cleared(error)
        end

      {:ok, %PluginAssignment{}} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp stale_as_cleared(error),
    do: if(RolloutArtifact.stale_write?(error), do: {:ok, []}, else: {:error, error})

  @impl true
  def tolerates_failures?(_rollout), do: false

  @impl true
  def rolls_back_on_failure?(_rollout), do: true

  @impl true
  def pin_failed_member(_target, _actor), do: {:error, :wasm_rollouts_tolerate_no_failures}

  @impl true
  # Promotion moves an owner only while it still holds the package the rollout
  # started from; the caller holds its row lock. An owner an operator has moved
  # to another package keeps it, and {:error, :owner_package_changed} lets the
  # coordinator end the rollout without promoting. An owner deleted during the
  # rollout returns {:error, :source_deleted}, which ends it canceled.
  def promote_source(%AddonRollout{source_type: :assignment} = rollout, actor) do
    with {:ok, assignment} <- owner(PluginAssignment, rollout.source_id, actor),
         :ok <- require_previous(assignment.plugin_package_id, rollout.previous_plugin_package_id) do
      update(
        assignment,
        :promote_rollout,
        Map.put(cleared_override(), :plugin_package_id, rollout.candidate_plugin_package_id),
        actor
      )
    end
  end

  def promote_source(%AddonRollout{source_type: :target_policy} = rollout, actor) do
    with {:ok, policy} <- owner(PluginTargetPolicy, rollout.source_id, actor),
         :ok <- require_previous(policy.plugin_package_id, rollout.previous_plugin_package_id),
         {:ok, _policy} <-
           policy
           |> Ash.Changeset.for_update(
             :promote_rollout,
             %{plugin_package_id: rollout.candidate_plugin_package_id},
             actor: actor
           )
           |> Ash.update(actor: actor, authorize?: true),
         {:ok, members} <- policy_members(policy, actor),
         {:ok, previous_by_member} <- member_previous_packages(rollout, actor) do
      promote_members(members, rollout, previous_by_member, actor)
    end
  end

  defp owner(resource, id, actor) do
    case get_by_id(resource, id, actor) do
      {:error, {:not_found, ^resource, _id}} -> {:error, :source_deleted}
      result -> result
    end
  end

  defp require_previous(stable_id, previous_id) do
    if same_id?(to_string(stable_id), to_string(previous_id)),
      do: :ok,
      else: {:error, :owner_package_changed}
  end

  defp member_previous_packages(rollout, actor) do
    AddonRolloutTarget
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(rollout_id == ^rollout.id and not is_nil(plugin_assignment_id))
    |> Ash.read(actor: actor)
    |> case do
      {:ok, targets} ->
        {:ok, Map.new(targets, &{&1.plugin_assignment_id, &1.previous_plugin_package_id})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Health evidence.

  @impl true
  def load_evidence([], _rollout, _actor), do: %{}

  def load_evidence(targets, rollout, actor) do
    targets = Enum.reject(targets, &is_nil(&1.plugin_assignment_id))
    on_no_evidence = normalize_policy(rollout.policy)["on_no_evidence"]

    with {:ok, stable_versions} <- stable_versions(targets, actor),
         {:ok, results} <- targets |> Enum.flat_map(&evidence_scope/1) |> stamped_results(),
         {:ok, baselines} <- baselines(targets, results, actor) do
      Map.new(targets, fn target ->
        id = target.plugin_assignment_id

        {id,
         %{
           stable_version: Map.get(stable_versions, id),
           on_no_evidence: on_no_evidence,
           results: Map.get(results, id, []),
           baseline: Map.get(baselines, id)
         }}
      end)
    else
      {:error, reason} ->
        Logger.warning("Wasm plugin rollout evidence read failed",
          rollout_id: rollout.id,
          reason: inspect(reason)
        )

        Map.new(targets, &{&1.plugin_assignment_id, %{unavailable: true}})
    end
  end

  @impl true
  def evidence_key(%AddonRolloutTarget{plugin_assignment_id: assignment_id}), do: assignment_id

  @impl true
  def observed_at(%{results: [newest | _]}), do: newest.observed_at
  def observed_at(_evidence), do: nil

  @impl true
  def candidate_ready?(nil, _candidate, _applied_at), do: false
  def candidate_ready?(%{unavailable: true}, _candidate, _applied_at), do: false

  def candidate_ready?(evidence, candidate, applied_at) do
    case verdict(evidence, candidate, applied_at) do
      :healthy -> true
      :unchanged -> true
      :failed -> false
      :pending -> false
      nil -> passes_without_evidence?(evidence, applied_at)
    end
  end

  @impl true
  def ready_reason(evidence, candidate, applied_at) do
    case verdict(evidence, candidate, applied_at) do
      :healthy -> @verified_reason
      :unchanged -> @unchanged_reason
      _ -> @no_evidence_reason
    end
  end

  @impl true
  def candidate_failed?(nil, _candidate, _applied_at), do: false
  def candidate_failed?(%{unavailable: true}, _candidate, _applied_at), do: false

  def candidate_failed?(evidence, candidate, applied_at),
    do: verdict(evidence, candidate, applied_at) == :failed

  @impl true
  def candidate_failure(evidence, candidate, applied_at) do
    if candidate_failed?(evidence, candidate, applied_at),
      do: {@unhealthy_reason, nil}
  end

  @impl true
  def failure_blocks_candidate?(%AddonRollout{blocked_reason: @unhealthy_reason} = rollout),
    do: Map.get(rollout.policy || %{}, "health_baseline") == @health_baseline

  def failure_blocks_candidate?(%AddonRollout{}), do: true

  # Recovery needs stamped evidence too: without it the target stays pending
  # until its deadline and is recorded as rollback_recovery_unverified.
  @impl true
  def recovered?(nil, _previous, _since), do: false
  def recovered?(%{unavailable: true}, _previous, _since), do: false

  def recovered?(evidence, previous, since), do: verdict(evidence, previous, since) == :healthy

  @impl true
  def converged?(%{stable_version: version}, candidate),
    do: Eligibility.version_at_least?(version, candidate.version)

  def converged?(_evidence, _candidate), do: false

  # Audit and telemetry.

  @impl true
  def audit_resource_type, do: "wasm_plugin_rollout"

  @impl true
  def telemetry_event, do: [:serviceradar, :plugins, :wasm_plugin_rollout, :transition]

  # The newest observation stamped with `package` and received since `since`
  # that says something about it decides: :healthy, :failed, or :unchanged when
  # it has only the problems the previous package already had. A pending one,
  # whose downstream ingest may still fail, says nothing yet. A problem judged
  # against a previous-package result that is not settled yet is :pending until
  # that result settles. Otherwise nil.
  defp verdict(nil, _package, _since), do: nil

  defp verdict(evidence, package, since) do
    known_problems = known_problems(evidence)

    evidence
    |> results_since(since)
    |> Enum.find_value(&classify(&1, package, known_problems))
  end

  # The problems of the newest result the previous package left before the
  # override, or :pending while that result is not settled. Only a result of
  # its own module counts.
  defp known_problems(%{baseline: %{package: package, results: results}}) do
    Enum.find_value(results, [], fn result ->
      if same_id?(result.package_id, package.id) and same_module?(result, package) and
           result.outcome != :indeterminate,
         do: if(result.settled?, do: problems(result), else: :pending)
    end)
  end

  defp known_problems(_evidence), do: []

  defp problems(%{outcome: outcome, ingest_failed?: ingest_failed?}) do
    if(outcome == :unknown, do: [:unknown_status], else: []) ++
      if(ingest_failed?, do: [:downstream_ingest], else: [])
  end

  defp passes_without_evidence?(evidence, applied_at) do
    evidence.on_no_evidence == @default_on_no_evidence and
      results_since(evidence, applied_at) == []
  end

  defp results_since(%{results: results}, %DateTime{} = since),
    do: Enum.filter(results, &(DateTime.compare(&1.received_at, since) != :lt))

  defp results_since(_evidence, _since), do: []

  defp classify(result, package, known_problems) do
    if same_id?(result.package_id, package.id) do
      problems = problems(result)
      own_module? = same_module?(result, package)

      cond do
        not own_module? and normalize_hash(result.content_hash) != nil -> :failed
        problems == [] and own_module? and result.settled? and result.outcome == :ran -> :healthy
        problems == [] -> nil
        known_problems == :pending -> :pending
        problems -- known_problems != [] -> :failed
        not own_module? or not result.settled? -> nil
        true -> :unchanged
      end
    end
  end

  defp same_module?(result, package) do
    hash = normalize_hash(result.content_hash)
    not is_nil(hash) and hash == normalize_hash(package.content_hash)
  end

  # The previous package's results before the override, for the targets whose
  # candidate reported a problem; nothing else needs them.
  defp baselines(targets, results, actor) do
    suspects =
      Enum.filter(targets, fn target ->
        target.state != :rollback_pending and not is_nil(target.override_applied_at) and
          results |> Map.get(target.plugin_assignment_id, []) |> Enum.any?(&(problems(&1) != []))
      end)

    package_ids = suspects |> Enum.map(& &1.previous_plugin_package_id) |> Enum.uniq()

    with {:ok, packages} <- previous_packages(package_ids, actor),
         {:ok, before} <- suspects |> Enum.map(&baseline_scope/1) |> stamped_results() do
      package_by_id = Map.new(packages, &{&1.id, &1})

      {:ok,
       for target <- suspects,
           package = Map.get(package_by_id, target.previous_plugin_package_id),
           into: %{} do
         id = target.plugin_assignment_id
         {id, %{package: package, results: Map.get(before, id, [])}}
       end}
    end
  end

  defp previous_packages([], _actor), do: {:ok, []}
  defp previous_packages(ids, actor), do: packages_by_id(ids, actor)

  defp stable_versions([], _actor), do: {:ok, %{}}

  defp stable_versions(targets, actor) do
    ids = Enum.map(targets, & &1.plugin_assignment_id)

    PluginAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.load(:plugin_package)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, assignments} ->
        {:ok,
         Map.new(assignments, fn assignment ->
           {assignment.id, package_version(assignment.plugin_package)}
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp package_version(%PluginPackage{version: version}), do: version
  defp package_version(_package), do: nil

  # Stamped observations per assignment, newest first.
  defp stamped_results(scopes) do
    read_at = DateTime.utc_now()

    with {:ok, reported} <- reported_observations(scopes),
         {:ok, downstream} <- downstream_outcomes(reported) do
      {:ok,
       reported
       |> Enum.map(fn {id, _agent, result} ->
         {id, ingested(result, Map.get(downstream, {id, result.observation_key}), read_at)}
       end)
       |> Enum.group_by(fn {id, _result} -> id end, fn {_id, result} -> result end)}
    end
  end

  defp ingested(result, "failed", _read_at), do: %{result | ingest_failed?: true}
  defp ingested(result, "succeeded", _read_at), do: result
  defp ingested(result, "settled", _read_at), do: result

  defp ingested(result, _no_downstream_row, read_at) do
    settled? = DateTime.diff(read_at, result.received_at, :second) >= @handler_settle_seconds
    %{result | settled?: settled?}
  end

  # Which results to read for a target: from its override (or, rolling back,
  # from its rollback) onward. One with neither has no evidence to read.
  defp evidence_scope(target) do
    case evidence_since(target) do
      nil -> []
      since -> [scope(target, since, nil, nil)]
    end
  end

  defp baseline_scope(target) do
    override = target.override_applied_at
    since = DateTime.shift(override, second: -@baseline_window_seconds)
    scope(target, since, override, target.previous_plugin_package_id)
  end

  defp scope(target, since, until, package_id) do
    %{
      assignment_id: target.plugin_assignment_id,
      agent_id: target.agent_uid,
      since: since,
      until: until,
      package_id: package_id
    }
  end

  defp evidence_since(%AddonRolloutTarget{state: :rollback_pending} = target),
    do: target.rollback_started_at

  defp evidence_since(target), do: target.override_applied_at

  defp reported_observations([]), do: {:ok, []}

  defp reported_observations(scopes) do
    case Repo.query(reported_observations_sql(), [
           Enum.map(scopes, & &1.assignment_id),
           Enum.map(scopes, & &1.agent_id),
           Enum.map(scopes, & &1.since),
           Enum.map(scopes, & &1.until),
           Enum.map(scopes, & &1.package_id),
           @evidence_rows_per_target
         ]) do
      {:ok, %{rows: rows}} -> {:ok, Enum.flat_map(rows, &reported_observation/1)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Each reported row is one observation. Freshness, order and the limit are the
  # server's receive time (created_at), comparable with the override time. The
  # agent-reported timestamp bounds nothing: an agent clock running behind would
  # otherwise hide the very results that decide the target. The assignment id
  # must appear in a row's details for its provenance to name it, which keeps
  # the rows to the target's own results; a scope's package id does the same for
  # one package's results.
  defp reported_observations_sql do
    """
    SELECT scope.assignment_id, scope.agent_id, status.created_at, status."timestamp", status.details
    FROM unnest($1::text[], $2::text[], $3::timestamptz[], $4::timestamptz[], $5::text[])
      AS scope(assignment_id, agent_id, since, until, package_id)
    CROSS JOIN LATERAL (
      SELECT result.created_at, result."timestamp", result.details
      FROM platform.service_status AS result
      WHERE result.service_type = 'plugin'
        AND result.agent_id = scope.agent_id
        AND result.created_at >= scope.since
        AND (scope.until IS NULL OR result.created_at < scope.until)
        AND strpos(result.details, scope.assignment_id) > 0
        AND (scope.package_id IS NULL OR strpos(result.details, scope.package_id) > 0)
        AND strpos(result.details, '"#{@reported_marker_key}"') > 0
      ORDER BY result.created_at DESC
      LIMIT $6
    ) AS status
    """
  end

  defp reported_observation([assignment_id, agent_id, received_at, observed_at, details]) do
    decoded = decode(details)

    case {PluginResultProvenance.from_details(decoded), Map.get(decoded, @reported_marker_key)} do
      {%{"assignment_id" => ^assignment_id} = provenance, %{} = marker} ->
        [
          {assignment_id, agent_id,
           %{
             received_at: received_at,
             observed_at: observed_at,
             observation_key: observation_key(marker),
             package_id: provenance["plugin_package_id"],
             content_hash: provenance["content_hash"],
             outcome: outcome(decoded),
             ingest_failed?: false,
             settled?: true
           }}
        ]

      _unstamped_or_another_assignment ->
        []
    end
  end

  # The {assignment, observation} pairs among `reported` whose downstream ingest
  # failed. The ingestor writes a downstream marker just after its observation's
  # timestamp and names the observation's timestamp and payload digest.
  defp downstream_outcomes(reported) do
    keyed =
      for {id, agent, %{observation_key: {_observed, digest}} = result} <- reported,
          do: {id, agent, result.observed_at, digest}

    if keyed == [] do
      {:ok, %{}}
    else
      {ids, agents, observed, digests} = unzip4(keyed)

      case Repo.query(failed_downstream_sql(), [
             ids,
             agents,
             observed,
             digests,
             @downstream_marker_window_seconds
           ]) do
        {:ok, %{rows: rows}} ->
          {:ok, rows |> Enum.flat_map(&downstream_marker/1) |> latest_outcomes()}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp failed_downstream_sql do
    """
    SELECT scope.assignment_id, result."timestamp", result.details
    FROM unnest($1::text[], $2::text[], $3::timestamptz[], $4::text[])
      AS scope(assignment_id, agent_id, observed_at, payload_digest)
    JOIN platform.service_status AS result
      ON result.service_type = 'plugin'
     AND result.agent_id = scope.agent_id
     AND result."timestamp" >= scope.observed_at - make_interval(secs => $5)
     AND result."timestamp" <= scope.observed_at + make_interval(secs => $5)
     AND strpos(result.details, scope.assignment_id) > 0
     AND strpos(result.details, scope.payload_digest) > 0
     AND strpos(result.details, '"downstream_ingest"') > 0
    """
  end

  defp downstream_marker([assignment_id, marked_at, details]) do
    decoded = decode(details)

    with %{"assignment_id" => ^assignment_id} <- PluginResultProvenance.from_details(decoded),
         %{"downstream_ingest" => %{"status" => status} = ingest} <- decoded,
         {_observed, _digest} = key <- observation_key(ingest) do
      [{{assignment_id, key}, marked_at, status}]
    else
      _ -> []
    end
  end

  # The ingestor timestamps an observation's markers in the order it writes
  # them, so the newest one is its current downstream outcome.
  defp latest_outcomes(markers) do
    markers
    |> Enum.group_by(fn {key, _marked_at, _status} -> key end)
    |> Map.new(fn {key, rows} ->
      {_key, _marked_at, status} = Enum.max_by(rows, &elem(&1, 1), DateTime)
      {key, status}
    end)
  end

  defp observation_key(%{"observation_timestamp" => observed, "payload_digest" => digest})
       when is_binary(observed) and is_binary(digest), do: {observed, digest}

  defp observation_key(_marker), do: nil

  # A determinate status means the plugin ran and judged its target, whatever it
  # judged: a CRITICAL target is not a failed plugin. UNKNOWN is the plugin, or
  # the host running it, failing to complete the run.
  defp outcome(%{"status" => status}) when is_binary(status) do
    case String.upcase(String.trim(status)) do
      "UNKNOWN" -> :unknown
      status when status in @determinate_statuses -> :ran
      _ -> :indeterminate
    end
  end

  defp outcome(_details), do: :indeterminate

  defp decode(details) when is_binary(details) do
    case Jason.decode(details) do
      {:ok, %{} = decoded} -> decoded
      _ -> %{}
    end
  end

  defp decode(_details), do: %{}

  defp normalize_hash(hash) when is_binary(hash) do
    case hash |> String.trim() |> String.downcase() |> String.replace_prefix("sha256:", "") do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_hash(_hash), do: nil

  defp same_id?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(left) == String.downcase(right)

  defp same_id?(_left, _right), do: false

  defp on_no_evidence(policy) when is_map(policy) do
    value = Map.get(policy, "on_no_evidence", Map.get(policy, :on_no_evidence))

    if to_string(value) in @on_no_evidence_values,
      do: to_string(value),
      else: @default_on_no_evidence
  end

  defp on_no_evidence(_policy), do: @default_on_no_evidence

  defp policy_members(policy, actor) do
    PluginAssignment
    |> Ash.Query.for_read(:all_partitions_for_policy, %{policy_id: to_string(policy.id)},
      actor: actor
    )
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(actor: actor)
  end

  # A member moves only from the package its target started from (the
  # policy's, for a member without a target). A member that moved meanwhile
  # keeps its package and only loses this rollout's override.
  defp promote_members(members, rollout, previous_by_member, actor) do
    candidate_id = rollout.candidate_plugin_package_id

    Enum.reduce_while(members, {:ok, []}, fn member, {:ok, notifications} ->
      ours? = member.rollout_id == rollout.id
      previous_id = Map.get(previous_by_member, member.id, rollout.previous_plugin_package_id)

      # The actor goes on the changeset too: AssignmentParams checks it when it
      # validates, and only a system actor may change a policy-owned row.
      result =
        cond do
          require_previous(member.plugin_package_id, previous_id) == :ok ->
            attrs =
              if ours?,
                do: Map.put(cleared_override(), :plugin_package_id, candidate_id),
                else: %{plugin_package_id: candidate_id}

            update(member, :promote_rollout, attrs, actor)

          ours? ->
            update(member, :clear_rollout_override, cleared_override(), actor)

          true ->
            {:ok, []}
        end

      case result do
        {:ok, member_notifications} -> {:cont, {:ok, member_notifications ++ notifications}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp require_enabled(%PluginAssignment{enabled: true}), do: :ok
  defp require_enabled(%PluginAssignment{}), do: {:error, :assignment_disabled}

  defp cleared_override,
    do: %{rollout_plugin_package_id: nil, rollout_id: nil, rollout_started_at: nil}

  defp unzip4(quads) do
    {Enum.map(quads, &elem(&1, 0)), Enum.map(quads, &elem(&1, 1)), Enum.map(quads, &elem(&1, 2)),
     Enum.map(quads, &elem(&1, 3))}
  end

  defp lock_assignment(id, actor) do
    PluginAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock("FOR UPDATE")
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, nil} -> {:error, {:not_found, PluginAssignment, id}}
      result -> result
    end
  end

  defp get_by_id(resource, id, actor) do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, nil} -> {:error, {:not_found, resource, id}}
      result -> result
    end
  end

  defp update(record, action, attrs, actor) do
    record
    |> Ash.Changeset.for_update(action, attrs, actor: actor)
    |> Ash.update(actor: actor, authorize?: true, return_notifications?: true)
    |> case do
      {:ok, _record, notifications} -> {:ok, notifications}
      {:error, reason} -> {:error, reason}
    end
  end
end
