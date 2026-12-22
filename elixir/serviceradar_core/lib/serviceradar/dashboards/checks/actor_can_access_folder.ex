defmodule ServiceRadar.Dashboards.Checks.ActorCanAccessFolder do
  @moduledoc """
  Filters dashboard folders to those the actor may list: owned, public, or
  reached through a folder grant on the folder or an ancestor.
  """

  use Ash.Policy.FilterCheck

  import Ash.Expr

  alias ServiceRadar.Dashboards.Checks.FolderGrant

  @impl true
  def describe(_opts), do: "actor can access dashboard folder"

  @impl true
  def filter(%{id: actor_id, role: :system}, _authorizer, _opts) when not is_nil(actor_id) do
    expr(true)
  end

  def filter(%{id: actor_id}, _authorizer, _opts) when not is_nil(actor_id) do
    FolderGrant.folder_visible(actor_id)
  end

  def filter(_actor, _authorizer, _opts), do: expr(visibility == :public)
end
