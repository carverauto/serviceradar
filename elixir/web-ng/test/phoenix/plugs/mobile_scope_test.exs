defmodule ServiceRadarWebNGWeb.Plugs.MobileScopeTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Auth.NarrowScopes
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  # One real request per allowlisted route. Add a line with each new entry.
  @requests [
    {"GET", "/api/mobile/v1/bootstrap"},
    {"POST", "/api/query"}
  ]

  test "every allowlisted route is requested here and exists in the router" do
    for {method, matcher} <- NarrowScopes.routes("mobile") do
      assert Enum.any?(@requests, fn {verb, path} -> verb == method and path =~ matcher end),
             "no sample request for #{method} #{inspect(matcher)}"
    end

    for {method, path} <- @requests do
      assert NarrowScopes.allowed?(["mobile"], method, path)

      assert %{route: route} = Phoenix.Router.route_info(Router, method, path, "host01.example.com")
      refute route =~ "*", "#{path} only matches a catch-all"
    end
  end

  test "administration, MCP and other methods stay out of reach" do
    for {method, path} <- [
          {"GET", "/api/admin/users"},
          {"POST", "/api/admin/plugin-packages"},
          {"POST", "/mcp"},
          {"GET", "/api/query"},
          {"POST", "/api/query/extra"},
          {"POST", "/api/mobile/v1/bootstrap"},
          {"GET", "/api/mobile/v1/bootstrap/extra"},
          {"POST", "/api/v2/rules"}
        ] do
      refute NarrowScopes.allowed?(["mobile"], method, path), "expected #{method} #{path} to be refused"
    end
  end
end
