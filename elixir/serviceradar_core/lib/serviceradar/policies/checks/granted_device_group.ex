defmodule ServiceRadar.Policies.Checks.GrantedDeviceGroup do
  @moduledoc """
  Filter check: the record belongs to a device group the actor holds a grant
  for, under one permission key.

  It builds `exists(<path>, device_group_id in ^ids)`, where `ids` are the
  actor's granted device group ids for the key, already expanded to every
  descendant group (`ServiceRadar.Identity.RBAC.granted_device_group_ids/3`).
  Because it is a filter, a read or a bulk update is narrowed to granted rows
  instead of being refused outright, and a single-record update outside the
  grant is forbidden.

  An actor with no grant for the key gets `false`, so the check can only ever
  widen access granted by another `authorize_if`; it never narrows it.

  ## Options

    * `:permission` - the scopable permission key (required)
    * `:path` - relationship path from the resource to its device group
      memberships (default `[:group_memberships]`, the path on
      `ServiceRadar.Inventory.Device`)
  """

  use Ash.Policy.FilterCheck

  alias ServiceRadar.Identity.RBAC

  require Ash.Expr

  @impl true
  def describe(opts) do
    "a device group of the record is granted #{Keyword.get(opts, :permission)} to the actor"
  end

  @impl true
  def filter(actor, _authorizer, opts) do
    permission = Keyword.fetch!(opts, :permission)
    path = Keyword.get(opts, :path, [:group_memberships])

    case RBAC.granted_device_group_ids(actor, permission) do
      [] -> false
      ids -> Ash.Query.Exists.new(path, Ash.Expr.expr(device_group_id in ^ids))
    end
  end
end
