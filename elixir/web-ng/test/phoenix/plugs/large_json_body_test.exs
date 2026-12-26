defmodule ServiceRadarWebNGWeb.Plugs.LargeJsonBodyTest do
  @moduledoc """
  Runs the router's own pipelines, so each route that takes a larger JSON
  document is checked with the order of authentication and parsing it ships with.
  """

  use ExUnit.Case, async: false

  import Plug.Conn

  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.DeclarativeCheckController
  alias ServiceRadarWebNGWeb.Api.DeviceController
  alias ServiceRadarWebNGWeb.Api.DeviceImportController
  alias ServiceRadarWebNGWeb.Api.PluginAssignmentController
  alias ServiceRadarWebNGWeb.Api.PluginPackageController
  alias ServiceRadarWebNGWeb.Api.ScanController
  alias ServiceRadarWebNGWeb.Api.SolutionPackController
  alias ServiceRadarWebNGWeb.Api.ValidationRunController
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  @envelope 67_108_864
  @definition 4_194_304
  @device_batch 8_388_608
  # The largest archive in base64, and 1 MiB for the fields sent with it.
  @solution_pack div(PackArchive.max_compressed_bytes() + 2, 3) * 4 + 1_048_576

  @routes [
    {"POST", "/api/v2/catalog/packs/import", SolutionPackController, :import_pack, @solution_pack},
    {"POST", "/api/v2/catalog/packs/export", SolutionPackController, :export_custom, @solution_pack},
    {"POST", "/api/v2/catalog/repositories/example/gitops/push", SolutionPackController, :gitops_push, @solution_pack},
    {"POST", "/api/admin/devices/import", DeviceImportController, :create, @device_batch},
    {"PATCH", "/api/devices/metadata/batch", DeviceController, :batch_update_metadata, @device_batch},
    {"POST", "/api/v1/validation-runs", ValidationRunController, :create, @device_batch},
    {"POST", "/api/v1/scans", ScanController, :create, @definition},
    {"POST", "/api/v2/declarative-checks", DeclarativeCheckController, :create, @definition},
    {"POST", "/api/v2/declarative-checks/import", DeclarativeCheckController, :import_check, @definition},
    {"POST", "/api/v2/declarative-checks/%69mport", DeclarativeCheckController, :import_check, @definition},
    {"POST", "/api/v2/declarative-checks/test-run", DeclarativeCheckController, :test_run_inline, @definition},
    {"POST", "/api/v2/declarative-checks/example-check/test-run", DeclarativeCheckController, :test_run, @definition},
    {"PUT", "/api/v2/declarative-checks/example-check", DeclarativeCheckController, :update, @definition},
    {"POST", "/api/admin/plugin-packages", PluginPackageController, :create, @definition},
    {"POST", "/api/admin/plugin-assignments", PluginAssignmentController, :create, @definition},
    {"PATCH", "/api/admin/plugin-assignments/example", PluginAssignmentController, :update, @definition}
  ]

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    previous_loader = Application.get_env(:serviceradar_web_ng, :auth_settings_loader)
    Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:error, :not_configured} end)

    if is_nil(Process.whereis(ServiceRadar.PubSub)) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end

    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)
    if is_nil(Process.whereis(RateLimiter)), do: start_supervised!(RateLimiter)

    on_exit(fn -> restore_env(:auth_settings_loader, previous_loader) end)
  end

  test "an unauthenticated request is refused without reading its body" do
    for {method, path, _controller, _action, _limit} <- @routes,
        content_type <- ["application/json", "application/vnd.api+json"] do
      conn = request(method, path, content_type, ~s({"value":"example"}))
      assert match?(%Plug.Conn.Unfetched{}, conn.body_params), "#{method} #{path}"

      assert Router.call(conn, Router.init([])).status == 401, "#{method} #{path}"
      refute_received :body_read, "#{method} #{path}"
    end
  end

  test "an authenticated request is parsed up to the cap of its route" do
    for {method, path, controller, action, limit} <- @routes do
      assert %{plug: ^controller, plug_opts: ^action, pipe_through: pipelines} = route_info(method, path)

      parsed = method |> request(path, "application/json", json(limit)) |> authenticated(pipelines)
      refute parsed.halted, "#{method} #{path}"
      assert %{"value" => _value} = parsed.body_params
      assert %{"value" => _value} = parsed.params
      assert_received :body_read

      refused = method |> request(path, "application/json", json(limit + 1)) |> authenticated(pipelines)
      assert refused.halted, "#{method} #{path}"
      assert refused.status == 400
      assert Jason.decode!(refused.resp_body) == %{"error" => "malformed_request"}
      assert_received :body_read
    end
  end

  def read_body(conn, opts, test_pid) do
    send(test_pid, :body_read)
    Plug.Conn.read_body(conn, opts)
  end

  defp request(method, path, content_type, body) do
    opts =
      SafeParsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason,
        body_reader: {__MODULE__, :read_body, [self()]},
        length: @envelope,
        file_length: @envelope
      )

    method
    |> Plug.Test.conn(path, body)
    |> put_req_header("content-type", content_type)
    |> SafeParsers.call(opts)
    |> Plug.Test.init_test_session(%{})
    # An anonymous session has no token to send; this test is about the body.
    |> put_private(:plug_skip_csrf_protection, true)
  end

  # Runs the pipelines of a route for a signed-in caller. Checking an API
  # credential needs the database, so the assigns it leaves stand in for it.
  defp authenticated(conn, pipelines) do
    user = %{id: "alice", email: "alice@example.com", role: :admin, role_profile_id: nil, status: :active}

    conn =
      conn
      |> assign(:current_scope, Scope.for_user(user, permissions: MapSet.new()))
      |> assign(:oauth_token_scope, "write plugin.publish")

    pipelines
    |> Enum.reject(&(&1 == :api_key_auth))
    |> Enum.reduce_while(conn, fn pipeline, conn ->
      conn = apply(Router, pipeline, [conn, []])
      if conn.halted, do: {:halt, conn}, else: {:cont, conn}
    end)
  end

  defp route_info(method, path) do
    Phoenix.Router.route_info(Router, method, URI.decode(path), "host01.example.com")
  end

  # A document of exactly `size` bytes.
  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
