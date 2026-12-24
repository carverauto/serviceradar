defmodule ServiceRadar.Plugins.Changes.ApplyPluginUpdatePolicy do
  @moduledoc """
  Records the update policy of a Wasm plugin assignment owner (a manual
  `PluginAssignment` or a `PluginTargetPolicy`); see
  `ServiceRadar.Plugins.PluginUpdatePolicy`.

  * Creating an owner without an explicit `update_policy` takes the provenance
    default of its package, and `update_policy_source` stays `:default`.
  * Supplying `update_policy` is an operator choice: `update_policy_source`
    becomes `:operator`.
  * Moving an owner to the package its plugin's automatic updates would move it
    to is upgrading, not choosing a version: the update policy stays as it is.
  * Moving it to any other package without supplying `update_policy` is choosing
    a concrete version: the owner becomes `:pinned`, chosen by the operator.

  Policy-materialized assignment rows (`source: :policy`) are written by
  reconcilers on their owner's behalf, so a package change there records
  nothing.
  """

  use Ash.Resource.Change

  alias Ash.Changeset.OriginalDataNotAvailable
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonRolloutEligibility
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginUpdatePolicy

  require Ash.Query

  @impl true
  def change(%{action_type: :create} = changeset, _opts, _context) do
    cond do
      param_provided?(changeset, :update_policy) ->
        Ash.Changeset.change_attribute(changeset, :update_policy_source, :operator)

      owner?(changeset) ->
        Ash.Changeset.change_attribute(
          changeset,
          :update_policy,
          changeset |> package_id() |> load_package() |> PluginUpdatePolicy.default_for()
        )

      true ->
        changeset
    end
  end

  def change(changeset, _opts, _context) do
    Ash.Changeset.atomic_update(changeset, update_changes(changeset))
  end

  @impl true
  def atomic(%{data: %OriginalDataNotAvailable{}} = changeset, _opts, _context) do
    if param_provided?(changeset, :plugin_package_id) and
         not param_provided?(changeset, :update_policy) do
      {:not_atomic, "telling a version choice from an upgrade needs the stored package"}
    else
      atomic_changes(changeset)
    end
  end

  def atomic(changeset, _opts, _context), do: atomic_changes(changeset)

  defp atomic_changes(changeset) do
    case update_changes(changeset) do
      changes when map_size(changes) == 0 -> :ok
      changes -> {:atomic, changes}
    end
  end

  defp update_changes(changeset) do
    cond do
      param_provided?(changeset, :update_policy) ->
        case changeset |> param(:update_policy) |> supplied_policy() do
          nil -> %{}
          policy -> %{update_policy: policy, update_policy_source: :operator}
        end

      owner?(changeset) and package_changed?(changeset) and not upgrade_to_latest?(changeset) ->
        %{update_policy: :pinned, update_policy_source: :operator}

      true ->
        %{}
    end
  end

  defp supplied_policy(policy) when policy in [:pinned, :track_latest_approved], do: policy
  defp supplied_policy("pinned"), do: :pinned
  defp supplied_policy("track_latest_approved"), do: :track_latest_approved
  defp supplied_policy(_policy), do: nil

  # PluginAssignment actions are never atomic, so the cast source is available.
  defp owner?(%{resource: PluginAssignment} = changeset) do
    Ash.Changeset.get_attribute(changeset, :source) != :policy
  end

  defp owner?(_changeset), do: true

  # Compared against the loaded row so that re-submitting the current package
  # (a form that always posts it) is not mistaken for a version choice.
  defp package_changed?(changeset) do
    with true <- param_provided?(changeset, :plugin_package_id),
         {:ok, proposed} <- cast_uuid(param(changeset, :plugin_package_id)) do
      cast_uuid(Map.get(changeset.data, :plugin_package_id)) != {:ok, proposed}
    else
      _ -> false
    end
  end

  defp upgrade_to_latest?(changeset) do
    with {:ok, proposed_id} <- cast_uuid(param(changeset, :plugin_package_id)),
         %PluginPackage{} = current <- load_package(changeset.data.plugin_package_id),
         {:ok, approved} <- approved_packages(current.plugin_id),
         {:ok, latest} <-
           AddonRolloutEligibility.latest_candidate(current, approved, changeset.data) do
      latest.id == proposed_id
    else
      _ -> false
    end
  end

  defp approved_packages(plugin_id) do
    PluginPackage
    |> Ash.Query.for_read(:approved)
    |> Ash.Query.filter(plugin_id == ^plugin_id)
    |> Ash.read(actor: SystemActor.system(:plugin_update_policy))
  end

  defp cast_uuid(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp cast_uuid(_value), do: :error

  defp package_id(changeset) do
    Ash.Changeset.get_attribute(changeset, :plugin_package_id) ||
      Map.get(changeset.data, :plugin_package_id)
  end

  defp load_package(nil), do: nil

  defp load_package(package_id) do
    PluginPackage
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^package_id)
    |> Ash.read_one(actor: SystemActor.system(:plugin_update_policy))
    |> case do
      {:ok, %PluginPackage{} = package} -> package
      _ -> nil
    end
  end

  defp param_provided?(changeset, attribute) do
    params = changeset.params || %{}
    Map.has_key?(params, attribute) or Map.has_key?(params, Atom.to_string(attribute))
  end

  defp param(changeset, attribute) do
    params = changeset.params || %{}
    Map.get(params, attribute, Map.get(params, Atom.to_string(attribute)))
  end
end
