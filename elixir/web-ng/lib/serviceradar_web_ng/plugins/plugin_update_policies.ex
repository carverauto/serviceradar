defmodule ServiceRadarWebNG.Plugins.PluginUpdatePolicies do
  @moduledoc """
  The update policy of each Wasm plugin assignment, as an operator sees it.

  The policy belongs to the assignment's owner: a manual assignment has its own,
  and a target policy decides for every assignment it created. Assignments of a
  credential rule follow the latest approved version. The `update_policy` stored
  on an assignment that has another owner is never consulted, so it is never
  shown either.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutCoordinator
  alias ServiceRadar.Plugins.AddonRolloutEligibility
  alias ServiceRadar.Plugins.AssignmentOwner
  alias ServiceRadar.Plugins.LatestApprovedPluginPackage
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadarWebNG.Plugins.AddonRolloutView
  alias ServiceRadarWebNG.Plugins.Assignments

  require Ash.Query

  @active_states [:pending, :running, :paused, :rolling_back]
  @failed_states [:failed, :rolled_back]

  @type owner :: {:assignment, String.t()} | {:target_policy, String.t()} | :credential_rule | :unknown
  @type view :: %{
          owner: owner(),
          owner_name: String.t() | nil,
          update_policy: :track_latest_approved | :pinned | nil,
          notes: [String.t()]
        }

  @doc """
  The update policy of each of `assignments`, keyed by assignment id. `packages`
  are the imported versions of their plugin.
  """
  @spec for_assignments([struct()], [struct()], term()) :: %{String.t() => view()}
  def for_assignments([], _packages, _scope), do: %{}

  def for_assignments(assignments, packages, scope) do
    policies = target_policies(assignments, scope)
    owner_ids = Enum.map(assignments, & &1.id) ++ Enum.map(policies, & &1.id)

    describe(assignments, packages, policies, latest_rollouts(owner_ids, scope))
  end

  @doc false
  def describe(assignments, packages, policies, rollouts) do
    policies_by_id = Map.new(policies, &{&1.id, &1})
    rollouts_by_owner = Map.new(rollouts, &{{&1.source_type, &1.source_id}, &1})

    Map.new(assignments, fn assignment ->
      view = owner_view(assignment, policies_by_id)
      rollout = Map.get(rollouts_by_owner, view.owner)
      {assignment.id, Map.put(view, :notes, notes(view, assignment, packages, rollout))}
    end)
  end

  @doc """
  Sets the update policy of a manual assignment or a target policy. Pinning also
  cancels the owner's automatic rollout, which would otherwise still move it.
  """
  @spec set(String.t(), String.t(), String.t(), term()) :: :ok | {:error, term()}
  def set(owner_type, id, update_policy, scope) when update_policy in ["track_latest_approved", "pinned"] do
    with {:ok, source_type} <- update_owner(owner_type, id, update_policy, scope) do
      if update_policy == "pinned", do: cancel_automatic_rollouts(source_type, id), else: :ok
    end
  end

  def set(_owner_type, _id, _update_policy, _scope), do: {:error, "unknown update policy"}

  defp update_owner("assignment", id, update_policy, scope) do
    with {:ok, assignment} <- Assignments.get(id, scope: scope),
         :ok <- ensure_manual(assignment),
         {:ok, _updated} <-
           assignment
           |> Ash.Changeset.for_update(:set_update_policy, %{update_policy: update_policy}, scope: scope)
           |> Ash.update() do
      {:ok, :assignment}
    end
  end

  defp update_owner("target_policy", id, update_policy, scope) do
    with {:ok, policy} <- Ash.get(PluginTargetPolicy, id, scope: scope),
         {:ok, _updated} <-
           policy
           |> Ash.Changeset.for_update(:update, %{update_policy: update_policy}, scope: scope)
           |> Ash.update() do
      {:ok, :target_policy}
    end
  end

  defp update_owner(_owner_type, _id, _update_policy, _scope), do: {:error, "unknown assignment owner"}

  defp ensure_manual(%{source: :policy}), do: {:error, :policy_owned_assignment}
  defp ensure_manual(_assignment), do: :ok

  defp cancel_automatic_rollouts(source_type, id) do
    actor = SystemActor.system(:plugin_update_policy)

    AddonRollout
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      artifact_kind == :wasm_plugin and source_type == ^source_type and source_id == ^id and
        trigger == :track_latest and state in ^@active_states
    )
    |> Ash.read(actor: actor)
    |> case do
      {:ok, rollouts} -> Enum.reduce_while(rollouts, :ok, &cancel_rollout(&1, &2, actor))
      {:error, reason} -> {:error, reason}
    end
  end

  defp cancel_rollout(rollout, :ok, actor) do
    case AddonRolloutCoordinator.cancel(rollout.id, actor: actor) do
      :ok -> {:cont, :ok}
      {:error, :rollout_not_active} -> {:cont, :ok}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp owner_view(%{source: :policy} = assignment, policies_by_id) do
    if AssignmentOwner.consolidated?(assignment.policy_id) do
      credential_rule_view()
    else
      case AssignmentOwner.owner(assignment.policy_id) do
        {:rule, _rule_id} -> credential_rule_view()
        {:policy, policy_id} -> target_policy_view(Map.get(policies_by_id, policy_id))
        :manual -> unknown_view()
      end
    end
  end

  defp owner_view(assignment, _policies_by_id) do
    %{owner: {:assignment, assignment.id}, owner_name: nil, update_policy: assignment.update_policy}
  end

  defp credential_rule_view do
    %{owner: :credential_rule, owner_name: nil, update_policy: :track_latest_approved}
  end

  defp target_policy_view(nil), do: unknown_view()

  defp target_policy_view(policy) do
    %{owner: {:target_policy, policy.id}, owner_name: policy.name, update_policy: policy.update_policy}
  end

  defp unknown_view, do: %{owner: :unknown, owner_name: nil, update_policy: nil}

  defp notes(%{update_policy: nil}, _assignment, _packages, _rollout), do: []

  defp notes(%{update_policy: update_policy}, assignment, packages, rollout) do
    current = Enum.find(packages, &(&1.id == assignment.plugin_package_id))
    next = next_version(current, packages)

    if update_policy == :pinned do
      if next, do: ["Not updating to #{next.version}: this version is pinned."], else: []
    else
      Enum.reject([rolled_back_note(next, rollout), awaiting_approval_note(current, packages)], &is_nil/1)
    end
  end

  # The version an automatic update would move the assignment to.
  defp next_version(nil, _packages), do: nil

  defp next_version(current, packages) do
    case AddonRolloutEligibility.latest_candidate(current, packages, %PluginAssignment{}) do
      {:ok, package} -> package
      _ -> nil
    end
  end

  defp rolled_back_note(%{id: id, version: version}, %{candidate_plugin_package_id: id, state: state} = rollout)
       when state in @failed_states do
    reason = AddonRolloutView.reason_label(rollout.blocked_reason || rollout.error) || "no reason was recorded"
    "The last update, to #{version}, was rolled back: #{reason}."
  end

  defp rolled_back_note(_next, _rollout), do: nil

  # A staged version newer than the assigned one and than every approved one.
  defp awaiting_approval_note(nil, _packages), do: nil

  defp awaiting_approval_note(current, packages) do
    staged = packages |> Enum.filter(&(&1.status == :staged)) |> LatestApprovedPluginPackage.latest()
    known = [current | Enum.filter(packages, &(&1.status == :approved))]

    if staged && LatestApprovedPluginPackage.latest([staged | known]).id == staged.id do
      "Version #{staged.version} is waiting for approval#{approval_subject(staged)}."
    end
  end

  # The reason `FirstPartyAutoApproval` recorded when it held the package.
  defp approval_subject(%{source_metadata: %{"auto_approval" => %{"reason" => "grant_widened"}}}),
    do: " of new permissions"

  defp approval_subject(_package), do: ""

  defp target_policies(assignments, scope) do
    ids =
      for %{source: :policy, policy_id: policy_id} <- assignments,
          {:policy, id} <- [AssignmentOwner.owner(policy_id)],
          {:ok, uuid} <- [Ecto.UUID.cast(id)],
          uniq: true,
          do: uuid

    if ids == [] do
      []
    else
      PluginTargetPolicy
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :name, :update_policy])
      |> Ash.read!(scope: scope)
    end
  end

  # The newest rollout of each owner.
  defp latest_rollouts(owner_ids, scope) do
    AddonRollout
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(artifact_kind == :wasm_plugin and source_id in ^owner_ids)
    |> Ash.Query.distinct([:source_type, :source_id])
    |> Ash.Query.distinct_sort(inserted_at: :desc)
    |> Ash.read!(scope: scope)
  end
end
