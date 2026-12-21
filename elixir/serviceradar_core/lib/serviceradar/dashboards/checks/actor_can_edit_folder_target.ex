defmodule ServiceRadar.Dashboards.Checks.ActorCanEditFolderTarget do
  @moduledoc """
  Verifies the actor may edit the folder a changeset files something into.

  Used for creating a folder under a parent, moving a folder or dashboard, and
  granting access on a folder. `:field` names the changeset attribute holding
  the target folder id. The check passes when that attribute is not being set
  to a folder (unchanged, or moved to the root), so it only ever guards the
  destination. Holders of the fleet-wide `analytics.dashboards.edit`
  permission may file into any folder.

  Filter checks cannot constrain a create (there is no row yet), hence a
  SimpleCheck that reads the folder as the system actor.
  """

  use Ash.Policy.SimpleCheck

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.Checks.FolderGrant
  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @impl true
  def describe(opts),
    do: "actor can edit the target dashboard folder (#{Keyword.get(opts, :field)})"

  @impl true
  def match?(%{id: actor_id, role: :system}, _context, _opts) when not is_nil(actor_id), do: true

  def match?(actor, %{changeset: %Ash.Changeset{} = changeset}, opts) when not is_nil(actor) do
    field = Keyword.fetch!(opts, :field)

    case target_folder_id(changeset, field) do
      nil -> true
      folder_id -> can_edit_folder?(actor, folder_id)
    end
  end

  def match?(_actor, _context, _opts), do: false

  @doc false
  def can_edit_folder?(actor, folder_id) do
    ActorHasPermission.match?(actor, [permission: "analytics.dashboards.edit"], %{}) or
      owns_or_edit_granted?(actor, folder_id)
  end

  defp owns_or_edit_granted?(%{id: actor_id}, folder_id) when not is_nil(actor_id) do
    case Ash.get(Folder, folder_id, actor: SystemActor.system(:dashboard_authorization)) do
      {:ok, %Folder{owner_id: owner_id}} when not is_nil(owner_id) ->
        to_string(owner_id) == to_string(actor_id) or
          FolderGrant.granted?(actor_id, folder_id, :edit)

      {:ok, %Folder{}} ->
        FolderGrant.granted?(actor_id, folder_id, :edit)

      _ ->
        false
    end
  end

  defp owns_or_edit_granted?(_actor, _folder_id), do: false

  defp target_folder_id(changeset, field) do
    cond do
      changeset.action_type == :create ->
        Ash.Changeset.get_attribute(changeset, field)

      Ash.Changeset.changing_attribute?(changeset, field) ->
        Ash.Changeset.get_attribute(changeset, field)

      true ->
        nil
    end
  end
end
