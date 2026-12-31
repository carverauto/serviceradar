defmodule ServiceRadarWebNGWeb.Plugs.RoutingL2NarrowScopesTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Auth.NarrowScopes

  @moduletag :db_free

  describe "routing.read narrow scope" do
    test "permits read-only GET access to routing endpoints" do
      for path <- [
            "/api/v1/routing/bgp",
            "/api/v1/routing/igp",
            "/api/v1/routing/bfd",
            "/api/v1/routing/l2vpn"
          ] do
        assert NarrowScopes.allowed?(["routing.read"], "GET", path),
               "expected routing.read to allow GET #{path}"
      end
    end

    test "denies mutations and unrelated endpoints" do
      refute NarrowScopes.allowed?(["routing.read"], "POST", "/api/v1/routing/bgp")
      refute NarrowScopes.allowed?(["routing.read"], "DELETE", "/api/v1/routing/bfd")
      refute NarrowScopes.allowed?(["routing.read"], "GET", "/api/v1/l2/vlans")
      refute NarrowScopes.allowed?(["routing.read"], "GET", "/api/admin/agents")
    end
  end

  describe "l2.read narrow scope" do
    test "permits read-only GET access to L2 and subnet explorer endpoints" do
      for path <- [
            "/api/v1/l2/vlans",
            "/api/v1/l2/stp",
            "/api/v1/l2/arp",
            "/api/v1/l2/fdb",
            "/api/v1/l2/lags",
            "/api/v1/ipam/subnets",
            "/api/v1/subnets/explore"
          ] do
        assert NarrowScopes.allowed?(["l2.read"], "GET", path),
               "expected l2.read to allow GET #{path}"
      end
    end

    test "denies mutations and unrelated endpoints" do
      refute NarrowScopes.allowed?(["l2.read"], "POST", "/api/v1/l2/vlans")
      refute NarrowScopes.allowed?(["l2.read"], "GET", "/api/v1/routing/bgp")
      refute NarrowScopes.allowed?(["l2.read"], "GET", "/api/admin/settings")
    end
  end
end
