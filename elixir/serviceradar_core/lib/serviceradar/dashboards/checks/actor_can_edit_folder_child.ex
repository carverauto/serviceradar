defmodule ServiceRadar.Dashboards.Checks.ActorCanEditFolderChild do
  @moduledoc """
  Filters folder access grants to those on folders the actor may edit.
  """

  use Ash.Policy.FilterCheck

  import Ash.Expr

  alias ServiceRadar.Dashboards.Checks.FolderGrant

  @impl true
  def describe(_opts), do: "actor can edit the grant's dashboard folder"

  @impl true
  def filter(%{id: actor_id, role: :system}, _authorizer, _opts) when not is_nil(actor_id) do
    expr(true)
  end

  def filter(%{id: actor_id}, _authorizer, _opts) when not is_nil(actor_id) do
    FolderGrant.grant_folder_editable(actor_id)
  end

  def filter(_actor, _authorizer, _opts), do: expr(false)
end
