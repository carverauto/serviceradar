defmodule ServiceRadarWebNGWeb.Plugs.ApiRateLimitRoutesTest do
  @moduledoc """
  Runs the router's own pipelines, so each scope is checked with the order of
  authentication and limit it ships with.
  """

  use ExUnit.Case, async: false

  import Plug.Conn

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  # Routes that take no signed-in user. Only these may share a limit per address.
  @address_limited [
    "/api/northbound/action-callbacks/:job_id",
    "/api/security/csp-report"
  ]

  # Signed-in API routes that have no request limit.
  @unlimited ["/api/admin/", "/v1/stream/"]

  @office {192, 0, 2, 10}
  @elsewhere {198, 51, 100, 10}

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    previous_loader = Application.get_env(:serviceradar_web_ng, :auth_settings_loader)
    Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:error, :not_configured} end)

    if is_nil(Process.whereis(ServiceRadar.PubSub)) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end

    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)
    if is_nil(Process.whereis(RateLimiter)), do: start_supervised!(RateLimiter)

    on_exit(fn -> restore_env(:serviceradar_web_ng, :auth_settings_loader, previous_loader) end)
  end

  setup do
    clear_limiter()
    on_exit(&clear_limiter/0)
  end

  test "only routes without a signed-in user share a limit per address" do
    paths = for route <- routes(), :rate_limit_api_default in route.pipe_through, uniq: true, do: route.path

    assert Enum.sort(paths) == @address_limited
  end

  test "every signed-in API route has a request limit" do
    signed_in =
      for route <- routes(),
          :rate_limit_api_user in route.pipe_through,
          pipeline <- route.pipe_through -- [:rate_limit_api_user],
          uniq: true,
          do: pipeline

    assert signed_in != []

    for route <- routes(),
        Enum.any?(route.pipe_through, &(&1 in signed_in)),
        not String.starts_with?(route.path, @unlimited) do
      assert Enum.any?(route.pipe_through, &limit?/1), "#{route.path} has no request limit"
    end
  end

  test "every per-user scope counts each user apart and refuses anonymous requests first" do
    shrink_user_limit(1)

    for {pipelines, path} <- per_user_scopes() do
      clear_limiter()

      # A limit that ran before authentication would answer the second one 429.
      for _ <- 1..2, do: assert(run(pipelines, @office, nil).status == 401, path)

      refute run(pipelines, @office, "alice").halted, path
      refute run(pipelines, @office, "bob").halted, path
      assert run(pipelines, @office, "alice").status == 429, path
    end
  end

  test "one user gets 600 requests a minute without using up a colleague's" do
    [{pipelines, _path} | _] = per_user_scopes()

    for _ <- 1..600, do: refute(run(pipelines, @office, "alice").halted)

    assert run(pipelines, @office, "alice").status == 429
    refute run(pipelines, @office, "bob").halted
  end

  test "routes without a signed-in user keep 120 requests a minute per address" do
    for path <- @address_limited do
      clear_limiter()
      pipelines = Enum.find(routes(), &(&1.path == path)).pipe_through

      for _ <- 1..120, do: refute(run(pipelines, @office, nil).halted)

      assert run(pipelines, @office, nil).status == 429
      refute run(pipelines, @elsewhere, nil).halted
    end

    # The used-up address does not hold back the people behind it.
    for {pipelines, path} <- per_user_scopes() do
      refute run(pipelines, @office, "alice").halted, path
    end
  end

  # One entry for each scope with its own pipelines, with a path to name it by.
  defp per_user_scopes do
    for route <- Enum.uniq_by(routes(), & &1.pipe_through),
        :rate_limit_api_user in route.pipe_through,
        do: {route.pipe_through, route.path}
  end

  defp limit?(pipeline), do: pipeline |> Atom.to_string() |> String.starts_with?("rate_limit_")

  # `forward` and socket routes answer any verb and are not matched by one.
  defp routes do
    for %{verb: verb, path: path} <- Phoenix.Router.routes(Router),
        verb != :*,
        method = verb |> Atom.to_string() |> String.upcase(),
        %{route: ^path} = info <- [Phoenix.Router.route_info(Router, method, path, "host01.example.com")],
        do: %{path: path, pipe_through: info.pipe_through}
  end

  defp run(pipelines, address, user_id) do
    conn =
      %{Plug.Test.conn(:get, "/") | remote_ip: address}
      |> Plug.Test.init_test_session(%{})
      |> fetch_query_params()
      |> sign_in(user_id)

    Enum.reduce_while(pipelines, conn, fn pipeline, conn ->
      conn = apply(Router, pipeline, [conn, []])
      if conn.halted, do: {:halt, conn}, else: {:cont, conn}
    end)
  end

  defp sign_in(conn, nil), do: conn

  defp sign_in(conn, user_id) do
    user = %{id: user_id, email: "#{user_id}@example.com", role: :viewer, role_profile_id: nil}
    assign(conn, :current_scope, Scope.for_user(user, permissions: MapSet.new()))
  end

  defp shrink_user_limit(limit) do
    previous = Application.get_env(:serviceradar_core, RateLimiter)
    on_exit(fn -> restore_env(:serviceradar_core, RateLimiter, previous) end)

    buckets = Map.put(Map.new((previous || [])[:buckets] || %{}), :api_user, limit: limit, window_seconds: 60)
    Application.put_env(:serviceradar_core, RateLimiter, Keyword.put(previous || [], :buckets, buckets))
  end

  defp clear_limiter do
    if :ets.whereis(RateLimiter.__table__()) != :undefined do
      :ets.delete_all_objects(RateLimiter.__table__())
    end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end
