defmodule ServiceRadarWebNGWeb.Api.PluginPackageControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ash.Expr
  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0, system_actor: 0]

  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.PluginStorageTestClient
  alias ServiceRadarWebNG.Test.HTTPWire
  alias ServiceRadarWebNG.TestSupport.PublishedMessages

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @ordinary 1_048_576
  @definition 4_194_304
  # The `:read_length` default of `Plug.Parsers.MULTIPART`: its first read
  # returns this many bytes of a longer body.
  @first_read 1_000_000
  @multipart "multipart/form-data; boundary=synthetic"
  @pack_import "/api/v2/catalog/packs/import"
  @part ~s(--synthetic\r\nContent-Disposition: form-data; name="value"\r\n\r\n)
  @file_part ~s(--synthetic\r\nContent-Disposition: form-data; name="value"; filename="example.bin"\r\n\r\n)
  @closing_boundary "\r\n--synthetic--\r\n"
  @missing_upload {400, "import requires a file upload, archive_base64, or files map"}
  @invalid_agent {400, "invalid_agent"}

  defmodule GitHubClient do
    @moduledoc false

    import Phoenix.ConnTest, only: []

    alias ServiceRadarWebNGWeb.Api.PluginPackageControllerTest

    @sha String.duplicate("c", 40)

    def fetch_body(url, opts), do: get(url, opts)

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/example-org/camera-check/commits/") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{"sha" => @sha, "commit" => %{"verification" => %{"verified" => false, "reason" => "unsigned"}}}
           }}

        String.contains?(url, "api.github.com/repos/example-org/camera-check") ->
          {:ok, %Req.Response{status: 200, body: %{"default_branch" => "main"}}}

        String.ends_with?(url, "/#{@sha}/plugin.yaml") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PluginPackageControllerTest.manifest())}}

        String.ends_with?(url, "/#{@sha}/plugin.wasm") ->
          {:ok, %Req.Response{status: 200, body: "camera check wasm payload"}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end
  end

  @manifest %{
    "id" => "unifi-protect-camera",
    "name" => "UniFi Protect Camera",
    "version" => "0.1.0",
    "entrypoint" => "run_check",
    "outputs" => "serviceradar.plugin_result.v1",
    "capabilities" => ["get_config", "submit_result"],
    "resources" => %{
      "requested_cpu_ms" => 1000,
      "requested_memory_mb" => 64
    },
    "permissions" => %{"allowed_domains" => ["192.168.1.1"]}
  }

  def manifest, do: @manifest

  setup do
    original = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    # Package blobs always go to the JetStream object store, and the DB lane has
    # no NATS, so blob writes go to the in-memory test client instead.
    store_name = :"sr_plugin_package_api_test_#{System.unique_integer([:positive])}"
    {:ok, _store} = PluginStorageTestClient.start_link(store_name)

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: PluginStorageTestClient,
      test_store: store_name,
      signing_secret: "test-secret"
    )

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:serviceradar_web_ng, :plugin_storage)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_storage, original)
      end
    end)

    :ok
  end

  test "POST /api/admin/plugin-packages stores no caller-supplied verification", %{conn: conn} do
    _plugin = create_plugin()

    conn =
      conn
      |> authorize_publisher()
      |> post(~p"/api/admin/plugin-packages", %{
        "plugin_id" => @manifest["id"],
        "name" => @manifest["name"],
        "version" => @manifest["version"],
        "entrypoint" => @manifest["entrypoint"],
        "outputs" => @manifest["outputs"],
        "manifest" => @manifest,
        "source_type" => "upload",
        "gpg_key_id" => "example-key",
        "gpg_verified_at" => "2024-01-02T03:04:05Z",
        "verification_status" => "verified",
        "verification_error" => "example verification note"
      })

    assert %{"id" => id, "gpg_key_id" => nil, "gpg_verified_at" => nil} = json_response(conn, 201)

    package = reload_package(id)
    assert package.source_type == :upload
    assert package.gpg_key_id == nil
    assert package.gpg_verified_at == nil
    assert package.verification_status == nil
    assert package.verification_error == nil
  end

  test "POST /api/admin/plugin-packages answers a fixed 503 when the store refuses the GitHub package", %{conn: conn} do
    original_client = Application.get_env(:serviceradar_web_ng, :github_http_client)
    original_token = Application.get_env(:serviceradar_web_ng, :github_token)
    original_policy = Application.get_env(:serviceradar_web_ng, :plugin_verification)
    Application.put_env(:serviceradar_web_ng, :github_http_client, GitHubClient)
    Application.put_env(:serviceradar_web_ng, :github_token, "")
    Application.put_env(:serviceradar_web_ng, :plugin_verification, require_gpg_for_github: false)

    on_exit(fn ->
      restore_env(:github_http_client, original_client)
      restore_env(:github_token, original_token)
      restore_env(:plugin_verification, original_policy)
    end)

    _plugin = create_plugin()
    PluginStorageTestClient.reject_next_put()

    conn =
      conn
      |> authorize_publisher()
      |> post(~p"/api/admin/plugin-packages", %{
        "source_type" => "github",
        "source_repo_url" => "https://github.com/example-org/camera-check",
        "source_commit" => ""
      })

    assert json_response(conn, 503) == %{"error" => "storage_unavailable"}

    assert [] ==
             PluginPackage
             |> Ash.Query.for_read(:read)
             |> Ash.Query.filter(expr(plugin_id == "unifi-protect-camera"))
             |> Ash.read!(actor: system_actor())
  end

  test "POST /api/admin/plugin-packages/:id/upload-url answers 503 without a signing secret", %{conn: conn} do
    _plugin = create_plugin()
    package = create_package()

    Application.put_env(
      :serviceradar_web_ng,
      :plugin_storage,
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_storage)
      |> Keyword.put(:signing_secret, nil)
    )

    conn =
      conn
      |> authorize_publisher()
      |> post(~p"/api/admin/plugin-packages/#{package.id}/upload-url", %{})

    assert json_response(conn, 503) == %{"error" => "signing_secret_not_configured"}
  end

  test "PUT /api/plugin-packages/:id/blob updates the package content hash", %{conn: _conn} do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    payload = "updated-wasm-binary"
    {:ok, {token, _expires_at}} = Storage.sign_token(:upload, package.id, object_key, 300)

    package =
      package
      |> Ash.Changeset.for_update(:update, %{wasm_object_key: object_key}, actor: system_actor())
      |> Ash.update!(actor: system_actor())

    conn =
      "PUT"
      |> Plug.Test.conn("/api/plugin-packages/#{package.id}/blob", payload)
      |> Plug.Conn.put_req_header("content-type", "application/wasm")
      |> Plug.Conn.put_req_header("x-serviceradar-plugin-token", token)
      |> ServiceRadarWebNGWeb.Endpoint.call([])

    assert conn.status == 201

    updated = reload_package(package.id)
    assert updated.content_hash == Storage.sha256(payload)
    assert updated.wasm_object_key == object_key
    assert Storage.blob_exists?(object_key)
  end

  test "PUT /api/plugin-packages/:id/blob returns only a fixed error on storage refusal", %{conn: _conn} do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    payload = "updated-wasm-binary"
    {:ok, {token, _expires_at}} = Storage.sign_token(:upload, package.id, object_key, 300)

    package =
      package
      |> Ash.Changeset.for_update(:update, %{wasm_object_key: object_key}, actor: system_actor())
      |> Ash.update!(actor: system_actor())

    PluginStorageTestClient.reject_next_put()

    conn =
      "PUT"
      |> Plug.Test.conn("/api/plugin-packages/#{package.id}/blob", payload)
      |> Plug.Conn.put_req_header("content-type", "application/wasm")
      |> Plug.Conn.put_req_header("x-serviceradar-plugin-token", token)
      |> ServiceRadarWebNGWeb.Endpoint.call([])

    assert json_response(conn, 503) == %{"error" => "storage_unavailable"}
  end

  # RFC 9112, section 9.6: a server that does not read a body to its end sends
  # `connection: close` and closes the connection after the response.
  test "PUT /api/plugin-packages/:id/blob closes the HTTP/1.1 connection only over the upload limit", %{conn: _conn} do
    limit = 16
    storage = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    Application.put_env(:serviceradar_web_ng, :plugin_storage, Keyword.put(storage, :max_upload_bytes, limit))

    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    {:ok, {token, _expires_at}} = Storage.sign_token(:upload, package.id, object_key, 300)

    package
    |> Ash.Changeset.for_update(:update, %{wasm_object_key: object_key}, actor: system_actor())
    |> Ash.update!(actor: system_actor())

    port = HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint)
    socket = HTTPWire.open_http1(port)
    path = "/api/plugin-packages/#{package.id}/blob"
    headers = [{"content-type", "application/wasm"}, {"x-serviceradar-plugin-token", token}]
    body = String.duplicate("a", limit + 1)

    {status, response_headers, response} = HTTPWire.http1(socket, "PUT", path, headers, body)

    assert {status, Jason.decode!(response)["error"]} == {413, "payload_too_large"}
    assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}
    assert HTTPWire.await_close(socket) == :closed

    Enum.reduce([:first, :second], HTTPWire.open_http2(port), fn attempt, conn ->
      {conn, {status, response_headers, response}} = HTTPWire.http2(conn, "PUT", path, headers, body)
      assert {status, Jason.decode!(response)["error"]} == {413, "payload_too_large"}, "#{attempt}"
      assert List.keyfind(response_headers, "connection", 0) == nil, "#{attempt}"
      conn
    end)

    refute Storage.blob_exists?(object_key)

    socket = HTTPWire.open_http1(port)
    body = String.duplicate("a", limit)

    for attempt <- ["first", "second"] do
      {status, response_headers, response} = HTTPWire.http1(socket, "PUT", path, headers, body)
      assert {status, response} == {201, ""}, attempt
      assert List.keyfind(response_headers, "connection", 0) == nil, attempt
    end

    assert Storage.blob_exists?(object_key)
  end

  test "PUT /api/plugin-packages/:id/blob rejects a token after the package is approved", %{
    conn: _conn
  } do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    original_payload = "original-wasm-binary"
    assert :ok = Storage.put_blob(object_key, original_payload)
    {:ok, {token, _expires_at}} = Storage.sign_token(:upload, package.id, object_key, 300)

    approved =
      package
      |> Ash.Changeset.for_update(:update, %{wasm_object_key: object_key}, actor: system_actor())
      |> Ash.update!(actor: system_actor())
      |> Ash.Changeset.for_update(:approve, %{approved_by: system_actor().id}, actor: system_actor())
      |> Ash.update!(actor: system_actor())

    conn =
      "PUT"
      |> Plug.Test.conn("/api/plugin-packages/#{approved.id}/blob", "replacement-wasm-binary")
      |> Plug.Conn.put_req_header("content-type", "application/wasm")
      |> Plug.Conn.put_req_header("x-serviceradar-plugin-token", token)
      |> ServiceRadarWebNGWeb.Endpoint.call([])

    assert conn.status == 401
    assert reload_package(approved.id).content_hash == approved.content_hash
    assert {:ok, {:binary, ^original_payload}} = Storage.fetch_blob(object_key)

    assert {:error, :package_not_staged} =
             Packages.upload_blob(package, "stale-socket-replacement", actor: system_actor())

    assert {:ok, {:binary, ^original_payload}} = Storage.fetch_blob(object_key)
  end

  test "POST /api/plugin-packages/:id/blob/download returns the blob when token is in header", %{
    conn: _conn
  } do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    payload = "downloadable-wasm-binary"
    assert :ok = Storage.put_blob(object_key, payload)
    {:ok, {token, _expires_at}} = Storage.sign_token(:download, package.id, object_key, 300)

    package =
      package
      |> Ash.Changeset.for_update(
        :update,
        # SHA-256 of "downloadable-wasm-binary"
        %{
          wasm_object_key: object_key,
          content_hash: "0286e835f33c25814bc26586948120fee001b13f77df06ee7f67c56666429f7c"
        },
        actor: system_actor()
      )
      |> Ash.update!(actor: system_actor())

    conn =
      "POST"
      |> Plug.Test.conn("/api/plugin-packages/#{package.id}/blob/download", "")
      |> Plug.Conn.put_req_header("x-serviceradar-plugin-token", token)
      |> ServiceRadarWebNGWeb.Endpoint.call([])

    assert conn.status == 200
    assert conn.resp_body == payload
    assert ["application/wasm; charset=utf-8"] = Plug.Conn.get_resp_header(conn, "content-type")
  end

  test "POST /api/plugin-packages/:id/blob/download refuses and audits a blob that does not match the package hash" do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    assert :ok = Storage.put_blob(object_key, "other-wasm-binary")
    {:ok, {token, _expires_at}} = Storage.sign_token(:download, package.id, object_key, 300)

    package
    |> Ash.Changeset.for_update(
      :update,
      # SHA-256 of "recorded-wasm-binary"
      %{
        wasm_object_key: object_key,
        content_hash: "a5d6600ee69a7d7e05cc9f7a9e4f728dd988be245eabfa1f33ef78ecdb6423a1"
      },
      actor: system_actor()
    )
    |> Ash.update!(actor: system_actor())

    PublishedMessages.capture()

    conn =
      "POST"
      |> Plug.Test.conn("/api/plugin-packages/#{package.id}/blob/download", "")
      |> Plug.Conn.put_req_header("x-serviceradar-plugin-token", token)
      |> ServiceRadarWebNGWeb.Endpoint.call([])

    assert conn.status == 404
    assert Jason.decode!(conn.resp_body) == %{"error" => "not_found"}

    audit = PublishedMessages.receive_audit_record(package.id)
    assert audit["unmapped"]["details"]["reason"] == "blob_hash_mismatch"
  end

  test "POST /api/plugin-packages/:id/blob/download rejects query-string token fallback", %{
    conn: _conn
  } do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    payload = "downloadable-wasm-binary"
    assert :ok = Storage.put_blob(object_key, payload)
    {:ok, {token, _expires_at}} = Storage.sign_token(:download, package.id, object_key, 300)

    package =
      package
      |> Ash.Changeset.for_update(:update, %{wasm_object_key: object_key}, actor: system_actor())
      |> Ash.update!(actor: system_actor())

    conn =
      "POST"
      |> Plug.Test.conn("/api/plugin-packages/#{package.id}/blob/download?token=#{token}", "")
      |> ServiceRadarWebNGWeb.Endpoint.call([])

    assert conn.status == 401
  end

  describe "a body behind authentication, over the wire" do
    setup do
      {:ok, token, _claims} = Guardian.create_access_token(admin_user_fixture())
      %{port: HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint), token: token}
    end

    test "a larger document over its limit closes an HTTP/1.1 connection and one read to its end does not",
         %{port: port, token: token} do
      headers = [{"authorization", "Bearer " <> token}, {"content-type", "application/json"}]
      refused = [json(@definition + 1), ~s({"value":)]

      for body <- refused do
        socket = HTTPWire.open_http1(port)
        {status, response_headers, response} = HTTPWire.http1(socket, "POST", "/api/v1/scans", headers, body)

        assert answer(status, response) == {400, "malformed_request"}
        assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}
        assert HTTPWire.await_close(socket) == :closed
      end

      socket = HTTPWire.open_http1(port)

      for attempt <- ["first", "second"] do
        {status, response_headers, response} =
          HTTPWire.http1(socket, "POST", "/api/v1/scans", headers, json(@ordinary + 1))

        assert answer(status, response) == @invalid_agent, attempt
        assert List.keyfind(response_headers, "connection", 0) == nil, attempt
      end

      Enum.reduce(refused ++ [json(@ordinary + 1)], HTTPWire.open_http2(port), fn body, conn ->
        {conn, {status, response_headers, response}} = HTTPWire.http2(conn, "POST", "/api/v1/scans", headers, body)

        expected = if body in refused, do: {400, "malformed_request"}, else: @invalid_agent
        assert answer(status, response) == expected

        assert List.keyfind(response_headers, "connection", 0) == nil
        conn
      end)
    end

    # RFC 2046, section 5.1.1: bytes after the closing boundary belong to the
    # body. The connection stays open only when the body was read to its end.
    test "a multipart upload keeps its connection only when its body was read to its end",
         %{port: port, token: token} do
      for {name, content_type, body, open?, expected} <- multipart_cases() do
        socket = HTTPWire.open_http1(port)
        headers = [{"authorization", "Bearer " <> token}, {"content-type", content_type}]
        {status, response_headers, response} = HTTPWire.http1(socket, "POST", @pack_import, headers, body)
        assert answer(status, response) == expected, name

        if open? do
          assert List.keyfind(response_headers, "connection", 0) == nil, name
          {again, again_headers, response} = HTTPWire.http1(socket, "POST", @pack_import, headers, body)
          assert answer(again, response) == expected, name
          assert List.keyfind(again_headers, "connection", 0) == nil, name
        else
          assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}, name
          assert HTTPWire.await_close(socket) == :closed, name
        end
      end
    end

    test "an HTTP/2 connection serves the next request after every multipart upload", %{port: port, token: token} do
      Enum.reduce(multipart_cases(), HTTPWire.open_http2(port), fn {name, content_type, body, _open?, expected}, conn ->
        headers = [{"authorization", "Bearer " <> token}, {"content-type", content_type}]

        Enum.reduce(["#{name}, first", "#{name}, second"], conn, fn attempt, conn ->
          {conn, {status, response_headers, response}} = HTTPWire.http2(conn, "POST", @pack_import, headers, body)
          assert answer(status, response) == expected, attempt
          assert List.keyfind(response_headers, "connection", 0) == nil, attempt
          conn
        end)
      end)
    end

    # RFC 9113, section 8.1: an HTTP/2 request ends with its own stream, so the
    # server answers at the closing boundary without waiting for the stream end.
    test "an HTTP/2 multipart upload is answered at its closing boundary", %{port: port, token: token} do
      headers = [{"authorization", "Bearer " <> token}, {"content-type", @multipart}]
      body = @part <> "example\r\n--synthetic--\r\n"

      {_conn, {status, response_headers, response}} =
        HTTPWire.http2(HTTPWire.open_http2(port), "POST", @pack_import, headers, body, false)

      assert answer(status, response) == @missing_upload
      assert List.keyfind(response_headers, "connection", 0) == nil
    end
  end

  # Each document but the last parses, so the pack import answers that it has no
  # pack file. Without a boundary the parser reads no part and leaves the body
  # unread. A field past the 1 MiB budget for fields is the parser's refusal.
  #
  # After the parser, the server reads and discards up to @ordinary bytes. The
  # two bodies that do not end within that are one byte longer than what the
  # server reads. A client that still has much to send when the server closes
  # gets a reset, which can discard the response before the test reads it.
  defp multipart_cases do
    complete = @part <> "example" <> @closing_boundary

    [
      {"complete", @multipart, complete, true, @missing_upload},
      {"short epilogue", @multipart, complete <> "epilogue", true, @missing_upload},
      {"end in the second read", @multipart, upload(2 * @first_read), true, @missing_upload},
      {"epilogue after the first read", @multipart, upload(@first_read) <> "epilogue", true, @missing_upload},
      {"epilogue past the budget", @multipart, pad(complete, @first_read + @ordinary + 1), false, @missing_upload},
      {"no boundary", "multipart/form-data", pad(@part, @ordinary + 1), false, @missing_upload},
      {"field over its budget", @multipart, @part <> :binary.copy("a", @ordinary + 1) <> @closing_boundary, false,
       {400, "malformed_request"}}
    ]
  end

  # A file upload of exactly `size` bytes that ends with its closing boundary.
  defp upload(size), do: pad(@file_part, size - byte_size(@closing_boundary)) <> @closing_boundary

  defp pad(prefix, size), do: prefix <> :binary.copy("a", size - byte_size(prefix))

  defp answer(status, body), do: {status, Jason.decode!(body)["error"]}

  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})

  defp authorize_publisher(conn) do
    {:ok, token, _claims} =
      Guardian.encode_and_sign(
        admin_user_fixture(),
        %{"typ" => "api", "scopes" => ["plugin.publish"]},
        token_type: "api"
      )

    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp reload_package(id) do
    PluginPackage
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(expr(id == ^id))
    |> Ash.read_one!(actor: system_actor())
  end

  defp create_plugin do
    Plugin
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: "unifi-protect-camera",
        name: "UniFi Protect Camera",
        description: "Test plugin"
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp create_package do
    PluginPackage
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: "unifi-protect-camera",
        name: "UniFi Protect Camera",
        version: "0.1.0",
        entrypoint: "run_check",
        outputs: "serviceradar.plugin_result.v1",
        manifest: @manifest,
        config_schema: %{},
        signature: %{}
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end
end
