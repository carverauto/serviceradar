defmodule ServiceRadarWebNG.Plugins.AddonUpdatePolicy do
  @moduledoc """
  Generic add-on update policy management for control-plane runtime endpoints.

  Applies an update policy (`manual_pin` or `track_latest_approved`) across all
  `AddonAssignment` and `AddonProfile` records for a given `addon_id` in one
  transaction, deriving `explicit_version_pin` from the policy. When switching
  to `manual_pin`, active automatic rollouts are canceled after the pin commits;
  the rollout coordinator rechecks a source's policy under lock before starting
  an automatic rollout, so none can start from the stale tracking policy.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonProfile
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutCoordinator

  require Ash.Query

  @active_rollout_states [:pending, :running, :paused, :rolling_back]

  @spec get_policy(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_policy(addon_id, opts \\ []) when is_binary(addon_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:control_plane_addon_policy))

    with {:ok, assignments} <- list_assignments(addon_id, actor),
         {:ok, profiles} <- list_profiles(addon_id, actor),
         {:ok, rollouts} <- list_active_auto_rollouts(addon_id, actor) do
      {:ok,
       %{
         addon_id: addon_id,
         assignments: Enum.map(assignments, &serialize_assignment/1),
         profiles: Enum.map(profiles, &serialize_profile/1),
         active_auto_rollouts: length(rollouts)
       }}
    end
  end

  @spec apply_policy(String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply_policy(addon_id, raw_policy, opts \\ []) when is_binary(addon_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:control_plane_addon_policy))

    with {:ok, update_policy} <- parse_policy(raw_policy),
         explicit_pin? = update_policy == :manual_pin,
         {:ok, {assignments_updated, profiles_updated}} <-
           update_sources(addon_id, update_policy, explicit_pin?, actor),
         {:ok, rollouts_canceled} <- maybe_cancel_auto_rollouts(addon_id, update_policy, actor) do
      {:ok,
       %{
         addon_id: addon_id,
         update_policy: Atom.to_string(update_policy),
         explicit_version_pin: explicit_pin?,
         assignments_updated: assignments_updated,
         profiles_updated: profiles_updated,
         rollouts_canceled: rollouts_canceled
       }}
    end
  end

  defp parse_policy("manual_pin"), do: {:ok, :manual_pin}
  defp parse_policy("track_latest_approved"), do: {:ok, :track_latest_approved}
  defp parse_policy(_), do: {:error, :invalid_update_policy}

  defp update_sources(addon_id, update_policy, explicit_pin?, actor) do
    Ash.transact([AddonAssignment, AddonProfile], fn ->
      with {:ok, assignments} <- list_assignments(addon_id, actor),
           {:ok, assignments_updated} <-
             set_policy(assignments, update_policy, explicit_pin?, actor),
           {:ok, profiles} <- list_profiles(addon_id, actor),
           {:ok, profiles_updated} <- set_policy(profiles, update_policy, explicit_pin?, actor) do
        {assignments_updated, profiles_updated}
      end
    end)
  end

  defp set_policy(sources, update_policy, explicit_pin?, actor) do
    Enum.reduce_while(sources, {:ok, 0}, fn source, {:ok, count} ->
      if source.update_policy == update_policy and source.explicit_version_pin == explicit_pin? do
        {:cont, {:ok, count}}
      else
        source
        |> Ash.Changeset.for_update(
          :set_update_policy,
          %{update_policy: update_policy, explicit_version_pin: explicit_pin?},
          actor: actor
        )
        |> Ash.update()
        |> case do
          {:ok, _} -> {:cont, {:ok, count + 1}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    end)
  end

  defp maybe_cancel_auto_rollouts(addon_id, :manual_pin, actor) do
    with {:ok, rollouts} <- list_active_auto_rollouts(addon_id, actor) do
      Enum.reduce_while(rollouts, {:ok, 0}, fn rollout, {:ok, count} ->
        case AddonRolloutCoordinator.cancel(rollout.id, actor: actor) do
          :ok -> {:cont, {:ok, count + 1}}
          {:error, :rollout_not_active} -> {:cont, {:ok, count}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp maybe_cancel_auto_rollouts(_addon_id, :track_latest_approved, _actor), do: {:ok, 0}

  defp list_assignments(addon_id, actor) do
    AddonAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(addon_id == ^addon_id)
    |> Ash.read(actor: actor)
  end

  defp list_profiles(addon_id, actor) do
    AddonProfile
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(addon_id == ^addon_id)
    |> Ash.read(actor: actor)
  end

  defp list_active_auto_rollouts(addon_id, actor) do
    AddonRollout
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      artifact_kind == :native_addon and addon_id == ^addon_id and
        trigger == :track_latest and state in ^@active_rollout_states
    )
    |> Ash.read(actor: actor)
  end

  defp serialize_assignment(assignment) do
    %{
      id: assignment.id,
      agent_uid: assignment.agent_uid,
      addon_package_id: assignment.addon_package_id,
      enabled: assignment.enabled,
      update_policy: Atom.to_string(assignment.update_policy),
      explicit_version_pin: assignment.explicit_version_pin
    }
  end

  defp serialize_profile(profile) do
    %{
      id: profile.id,
      name: profile.name,
      addon_package_id: profile.addon_package_id,
      enabled: profile.enabled,
      update_policy: Atom.to_string(profile.update_policy),
      explicit_version_pin: profile.explicit_version_pin
    }
  end
end
