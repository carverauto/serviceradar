defmodule ServiceRadarWebNGWeb.Router.RemoteAccessCSRFTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  test "a cookie request without a CSRF token fails before starting a remote session" do
    conn =
      :post
      |> Plug.Test.conn("/api/remote-access/sessions")
      |> Plug.Test.init_test_session(%{"session" => "synthetic"})
      |> Plug.Conn.put_req_header("accept", "application/json")
      |> Plug.Conn.put_private(:phoenix_endpoint, ServiceRadarWebNGWeb.Endpoint)

    reason = catch_error(Router.call(conn, Router.init([])))
    assert %Plug.CSRFProtection.InvalidCSRFTokenError{} = Map.get(reason, :reason, reason)
  end

  test "every mutating remote access route uses the authenticated API pipeline" do
    routes =
      for route <- Phoenix.Router.routes(Router),
          route.verb in [:post, :put, :patch, :delete],
          String.starts_with?(route.path, "/api/remote-access/"),
          do: route

    assert Enum.any?(routes, &(&1.path == "/api/remote-access/sessions" and &1.verb == :post))

    for route <- routes do
      verb = route.verb |> to_string() |> String.upcase()
      info = Phoenix.Router.route_info(Router, verb, route.path, "example.com")
      assert :api_auth in info.pipe_through, "#{verb} #{route.path}"
    end
  end
end
