defmodule ServiceRadarWebNGWeb.Plugs.LargeJsonBodyTest do
  @moduledoc """
  Runs the router's own pipelines, so each route that takes a larger JSON
  document or a file upload is checked with the order of authentication and
  parsing it ships with.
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
  alias ServiceRadarWebNGWeb.DashboardPackagePublishController
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  @envelope 67_108_864
  @ordinary 1_048_576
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

  # The endpoint's file limit, and the cap that it gives the route. A smaller
  # endpoint limit stands in for the 64 MiB that package publish takes.
  @upload_routes [
    {"/api/v1/dashboard-packages", DashboardPackagePublishController, :create, 2_097_152, 2_097_152},
    {"/api/v2/catalog/packs/import", SolutionPackController, :import_pack, @envelope, 8_388_608}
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

  test "an authenticated request can carry the largest documents its route describes" do
    for {method, path, field, entries} <- [
          {"POST", "/api/v1/scans", "targets", scan_targets(@definition)},
          {"PATCH", "/api/devices/metadata/batch", "devices", devices_with_facts()},
          {"POST", "/api/admin/devices/import", "devices", devices_with_metadata()}
        ] do
      assert %{pipe_through: pipelines} = route_info(method, path)
      body = Jason.encode!(%{field => entries})
      assert byte_size(body) > @ordinary

      parsed = method |> request(path, "application/json", body) |> authenticated(pipelines)
      refute parsed.halted, "#{method} #{path}"
      assert parsed.body_params[field] == entries, "#{method} #{path}"
    end
  end

  test "an unauthenticated upload is refused without reading its body" do
    for {path, _controller, _action, _file_length, _limit} <- @upload_routes do
      conn = upload(path, file_part("example"))
      assert match?(%Plug.Conn.Unfetched{}, conn.body_params), path

      refused = Router.call(conn, Router.init([]))
      assert refused.status == 401, path
      assert match?(%Plug.Conn.Unfetched{}, refused.body_params), path
    end
  end

  test "a package upload without the publish scope is refused without reading its body" do
    path = "/api/v1/dashboard-packages"
    assert %{pipe_through: pipelines} = route_info("POST", path)

    refused = path |> upload(file_part("example")) |> authenticated(pipelines, "write")
    assert refused.status == 403
    assert match?(%Plug.Conn.Unfetched{}, refused.body_params)
  end

  test "an authenticated upload stores files up to the cap of its route" do
    for {path, controller, action, file_length, limit} <- @upload_routes do
      assert %{plug: ^controller, plug_opts: ^action, pipe_through: pipelines} = route_info("POST", path)

      parsed = path |> upload(file_part(:binary.copy("f", limit)), file_length) |> authenticated(pipelines)
      refute parsed.halted, path
      assert %Plug.Upload{path: stored} = parsed.body_params["file"]
      assert File.stat!(stored).size == limit

      refused = path |> upload(file_part(:binary.copy("f", limit + 1)), file_length) |> authenticated(pipelines)
      assert refused.halted, path
      assert refused.status == 400
      assert Jason.decode!(refused.resp_body) == %{"error" => "malformed_request"}
    end
  end

  test "an authenticated upload keeps no more than the ordinary cap in memory" do
    text = ~s(Content-Disposition: form-data; name="note"\r\n\r\n) <> :binary.copy("a", @ordinary)

    for {path, _controller, _action, _file_length, _limit} <- @upload_routes do
      assert %{pipe_through: pipelines} = route_info("POST", path)

      refused = path |> upload(text) |> authenticated(pipelines)
      assert refused.halted, path
      assert refused.status == 400
    end
  end

  def read_body(conn, opts, test_pid) do
    send(test_pid, :body_read)
    Plug.Conn.read_body(conn, opts)
  end

  defp upload(path, part, file_length \\ @envelope) do
    body = "--synthetic\r\n" <> part <> "\r\n--synthetic--\r\n"
    request("POST", path, "multipart/form-data; boundary=synthetic", body, file_length)
  end

  defp file_part(content) do
    ~s(Content-Disposition: form-data; name="file"; filename="example.bin"\r\n) <>
      "Content-Type: application/octet-stream\r\n\r\n" <> content
  end

  defp request(method, path, content_type, body, file_length \\ @envelope) do
    opts =
      SafeParsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason,
        body_reader: {__MODULE__, :read_body, [self()]},
        length: @envelope,
        file_length: file_length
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
  defp authenticated(conn, pipelines, token_scope \\ "write plugin.publish dashboard.publish") do
    user = %{id: "alice", email: "alice@example.com", role: :admin, role_profile_id: nil, status: :active}

    conn =
      conn
      |> assign(:current_scope, Scope.for_user(user, permissions: MapSet.new()))
      |> assign(:oauth_token_scope, token_scope)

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

  # As many addresses as fit in a document of `size` bytes.
  defp scan_targets(size) do
    addresses = for prefix <- ["192.0.2.", "198.51.100."], host <- 0..255, do: prefix <> Integer.to_string(host)
    count = div(size - byte_size(~s({"targets":)), byte_size(Jason.encode!(addresses)))

    addresses |> List.duplicate(count) |> List.flatten()
  end

  # The most devices and facts that one batch may write.
  defp devices_with_facts do
    facts = Map.new(1..32, &{"fact_#{&1}", String.duplicate("v", 40)})
    for index <- 1..1000, do: %{"uid" => "device-#{index}", "facts" => facts}
  end

  # The most devices that one import takes, with about 16 KiB of short values each.
  defp devices_with_metadata do
    metadata = Map.new(1..490, &{"key_#{&1}", String.duplicate("v", 20)})
    for index <- 1..500, do: %{"hostname" => "host#{index}.example.com", "ip" => "192.0.2.21", "metadata" => metadata}
  end

  # A document of exactly `size` bytes.
  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
