defmodule ServiceRadar.Identity.RBAC.AuthorizationContextTest do
  # Grant expansion decides which devices a scoped writer may change: a missed
  # descendant under-grants, an over-reaching walk or a leaked key over-grants.
  use ExUnit.Case, async: true

  alias ServiceRadar.Identity.RBAC.AuthorizationContext

  # region -> site_a -> closet_a1 ; region -> site_b ; other (separate root)
  @parents %{
    "region" => nil,
    "site_a" => "region",
    "closet_a1" => "site_a",
    "site_b" => "region",
    "other" => nil
  }

  test "a grant covers the granted group and every descendant, and nothing else" do
    assert AuthorizationContext.expand([{"site_a", ["devices.update"]}], @parents) ==
             %{"devices.update" => ["closet_a1", "site_a"]}

    assert AuthorizationContext.expand([{"region", ["devices.update"]}], @parents) ==
             %{"devices.update" => ["closet_a1", "region", "site_a", "site_b"]}
  end

  test "keys expand independently and overlapping grants are deduplicated" do
    grants = [
      {"region", ["devices.cameras.view"]},
      {"site_a", ["devices.update", "devices.cameras.view"]},
      {"other", ["devices.update"]}
    ]

    assert AuthorizationContext.expand(grants, @parents) == %{
             "devices.cameras.view" => ["closet_a1", "region", "site_a", "site_b"],
             "devices.update" => ["closet_a1", "other", "site_a"]
           }
  end

  test "keys a grant may not confer never reach the expanded context" do
    assert AuthorizationContext.expand(
             [{"site_b", ["devices.delete", "devices.groups.assign", "devices.update"]}],
             @parents
           ) == %{"devices.update" => ["site_b"]}

    assert AuthorizationContext.expand([{"site_b", ["devices.delete"]}], @parents) == %{}
  end

  test "a cycle in stored parent links terminates" do
    parents = %{"a" => "b", "b" => "a", "c" => "b"}

    assert AuthorizationContext.expand([{"a", ["devices.update"]}], parents) ==
             %{"devices.update" => ["a", "b", "c"]}
  end
end
