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

  # Pipelines that sign in the user for /api, /api/v2, recordings and playlists,
  # routes answering other formats and the session keepalive.
  @signed_in [:api_auth, :archive_media_api, :archive_playlist_api, :api_auth_any_format, :session_keepalive]

  # Signed-in API routes that have no request limit.
  @unlimited ["/api/admin/", "/v1/stream/"]

  # Per-user buckets: the API limit, and camera snapshots keyed the same way.
  @per_user_buckets [:api_user, :camera_snapshot]

  @browser_accept "text/html,application/xhtml+xml,*/*;q=0.8"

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

  test "every signed-in pipeline serves routes outside the unlimited list" do
    covered = for {pipelines, _path} <- per_user_scopes(), pipeline <- pipelines, uniq: true, do: pipeline

    for pipeline <- @signed_in, do: assert(pipeline in covered, "#{pipeline} serves no route outside @unlimited")
  end

  test "every signed-in scope counts each user apart and refuses anonymous requests first" do
    shrink_user_limits(1)

    for {pipelines, path} <- per_user_scopes() do
      clear_limiter()

      # A limit that ran before authentication would answer the second one 429.
      for _ <- 1..2, do: assert(run(pipelines, @office, nil).status == 401, path)

      refute run(pipelines, @office, "alice").halted, path
      refute run(pipelines, @office, "bob").halted, path
      assert run(pipelines, @office, "alice").status == 429, "#{path} has no per-user limit"
    end
  end

  test "a browser-shaped request over the limit gets 429, not a sign-in redirect" do
    shrink_user_limits(1)

    for {pipelines, path} <- per_user_scopes() do
      clear_limiter()

      refute run(pipelines, @office, "alice", @browser_accept).halted, path
      denied = run(pipelines, @office, "alice", @browser_accept)

      assert denied.status == 429, path
      assert get_resp_header(denied, "location") == [], path
      assert get_resp_header(denied, "retry-after") != [], path
    end
  end

  test "one user gets 600 requests a minute without using up a colleague's" do
    {pipelines, _path} = Enum.find(per_user_scopes(), fn {pipelines, _path} -> :api_auth in pipelines end)

    for _ <- 1..600, do: refute(run(pipelines, @office, "alice").halted)

    assert run(pipelines, @office, "alice").status == 429
    refute run(pipelines, @office, "bob").halted
  end

  test "routes without a signed-in user keep 120 requests a minute per address" do
    for path <- @address_limited do
      clear_limiter()
      pipelines = Enum.find(routes(), &(&1.path == path)).pipe_through

      for _ <- 1..120, do: refute(run(pipelines, @office, nil).halted)

      denied = run(pipelines, @office, nil, @browser_accept)
      assert denied.status == 429, path
      assert get_resp_header(denied, "location") == [], path
      refute run(pipelines, @elsewhere, nil).halted
    end

    # The used-up address does not hold back the people behind it.
    for {pipelines, path} <- per_user_scopes() do
      refute run(pipelines, @office, "alice").halted, path
    end
  end

  # One entry for each limited signed-in scope with its own pipelines, with a
  # path to name it by.
  defp per_user_scopes do
    routes()
    |> Enum.filter(&Enum.any?(&1.pipe_through, fn pipeline -> pipeline in @signed_in end))
    |> Enum.reject(&String.starts_with?(&1.path, @unlimited))
    |> Enum.uniq_by(& &1.pipe_through)
    |> Enum.map(&{&1.pipe_through, &1.path})
  end

  # `forward` and socket routes answer any verb and are not matched by one.
  defp routes do
    for %{verb: verb, path: path} <- Phoenix.Router.routes(Router),
        verb != :*,
        method = verb |> Atom.to_string() |> String.upcase(),
        %{route: ^path} = info <- [Phoenix.Router.route_info(Router, method, path, "host01.example.com")],
        do: %{path: path, pipe_through: info.pipe_through}
  end

  defp run(pipelines, address, user_id, accept \\ nil) do
    conn =
      %{Plug.Test.conn(:get, "/") | remote_ip: address}
      |> put_accept(accept)
      |> Plug.Test.init_test_session(%{})
      |> fetch_query_params()
      |> sign_in(user_id)

    Enum.reduce_while(pipelines, conn, fn pipeline, conn ->
      conn = apply(Router, pipeline, [conn, []])
      if conn.halted, do: {:halt, conn}, else: {:cont, conn}
    end)
  end

  defp put_accept(conn, nil), do: conn
  defp put_accept(conn, accept), do: put_req_header(conn, "accept", accept)

  defp sign_in(conn, nil), do: conn

  defp sign_in(conn, user_id) do
    user = %{id: user_id, email: "#{user_id}@example.com", role: :viewer, role_profile_id: nil}
    assign(conn, :current_scope, Scope.for_user(user, permissions: MapSet.new()))
  end

  defp shrink_user_limits(limit) do
    previous = Application.get_env(:serviceradar_core, RateLimiter)
    on_exit(fn -> restore_env(:serviceradar_core, RateLimiter, previous) end)

    buckets =
      Enum.reduce(@per_user_buckets, Map.new((previous || [])[:buckets] || %{}), fn bucket, buckets ->
        Map.put(buckets, bucket, limit: limit, window_seconds: 60)
      end)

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
