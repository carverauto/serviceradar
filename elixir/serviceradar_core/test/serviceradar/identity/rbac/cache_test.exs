defmodule ServiceRadar.Identity.RBAC.CacheTest do
  # A revocation invalidates the cache after its commit. A load that read the
  # old grants before that invalidation must not then publish them, or the
  # revoked access is served from the cache until the entry expires.
  use ExUnit.Case, async: false

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache

  setup do
    if is_nil(Process.whereis(Cache)), do: start_supervised!(Cache)
    %{user_id: "cache-test-#{System.unique_integer([:positive])}"}
  end

  test "a load no invalidation overtook is cached", %{user_id: user_id} do
    generation = Cache.generation(user_id)
    Cache.put(user_id, context(["site"]), generation)

    assert {:ok, %AuthorizationContext{} = cached} = Cache.get(user_id)
    assert AuthorizationContext.device_group_ids(cached, "devices.update") == ["site"]
  end

  test "a load overtaken by the user's invalidation is never served", %{user_id: user_id} do
    generation = Cache.generation(user_id)
    Cache.invalidate(user_id)
    Cache.put(user_id, context(["revoked"]), generation)

    assert Cache.get(user_id) == :miss
  end

  test "a load overtaken by a full invalidation is never served", %{user_id: user_id} do
    generation = Cache.generation(user_id)
    Cache.invalidate_all()
    Cache.put(user_id, context(["revoked"]), generation)

    assert Cache.get(user_id) == :miss
  end

  test "another user's invalidation leaves a load in flight alone", %{user_id: user_id} do
    generation = Cache.generation(user_id)
    Cache.invalidate(user_id <> "-other")
    Cache.put(user_id, context(["site"]), generation)

    assert {:ok, _cached} = Cache.get(user_id)
  end

  defp context(group_ids) do
    %AuthorizationContext{
      permissions: MapSet.new(["devices.view"]),
      device_group_ids: %{"devices.update" => group_ids}
    }
  end
end
