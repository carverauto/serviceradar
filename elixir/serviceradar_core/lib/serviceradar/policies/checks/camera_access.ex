defmodule ServiceRadar.Policies.Checks.CameraAccess do
  @moduledoc """
  Filter check applying `ServiceRadar.Camera.Access` to camera records.

  A fleet-wide holder of the permission reads every row, a user with device group
  grants reads the rows of cameras in those groups or their descendants, and
  anybody else reads none. Because it is a filter, a camera outside the actor's
  scope is absent, exactly like one that does not exist.

  ## Options

    * `:permission` - the scopable camera permission key (required)
    * `:path` - relationships from the record to its camera source, `[]` on
      `ServiceRadar.Camera.Source` itself (default `[:camera_source]`)
  """

  use Ash.Policy.FilterCheck

  alias ServiceRadar.Camera.Access

  require Ash.Expr

  @impl true
  def describe(opts) do
    "the camera is in the actor's #{Keyword.get(opts, :permission)} scope"
  end

  @impl true
  def filter(actor, _authorizer, opts) do
    path = Keyword.get(opts, :path, [:camera_source]) ++ [:device_group_memberships]

    case Access.scope(actor, Keyword.fetch!(opts, :permission)) do
      :all -> true
      {:device_groups, []} -> false
      {:device_groups, ids} -> Ash.Query.Exists.new(path, Ash.Expr.expr(device_group_id in ^ids))
    end
  end
end
