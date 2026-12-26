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
  @multipart "multipart/form-data; boundary=synthetic"
  @part ~s(--synthetic\r\nContent-Disposition: form-data; name="value"\r\n\r\n)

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

  test "PUT /api/plugin-packages/:id/blob updates the package content hash", %{conn: _conn} do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    payload = "updated-wasm-binary"
    {token, _expires_at} = Storage.sign_token(:upload, package.id, object_key, 300)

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

  # RFC 9112, section 9.6: a server that does not read a body to its end sends
  # `connection: close` and closes the connection after the response.
  test "PUT /api/plugin-packages/:id/blob over the upload limit closes the HTTP/1.1 connection", %{conn: _conn} do
    limit = 16
    storage = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    Application.put_env(:serviceradar_web_ng, :plugin_storage, Keyword.put(storage, :max_upload_bytes, limit))

    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    {token, _expires_at} = Storage.sign_token(:upload, package.id, object_key, 300)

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
  end

  test "PUT /api/plugin-packages/:id/blob rejects a token after the package is approved", %{
    conn: _conn
  } do
    _plugin = create_plugin()
    package = create_package()
    object_key = Storage.object_key_for(package)
    original_payload = "original-wasm-binary"
    assert :ok = Storage.put_blob(object_key, original_payload)
    {token, _expires_at} = Storage.sign_token(:upload, package.id, object_key, 300)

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
    {token, _expires_at} = Storage.sign_token(:download, package.id, object_key, 300)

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
    {token, _expires_at} = Storage.sign_token(:download, package.id, object_key, 300)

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
    {token, _expires_at} = Storage.sign_token(:download, package.id, object_key, 300)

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

      for body <- [json(@definition + 1), ~s({"value":)] do
        socket = HTTPWire.open_http1(port)
        {status, response_headers, _body} = HTTPWire.http1(socket, "POST", "/api/v1/scans", headers, body)

        assert status == 400
        assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}
        assert HTTPWire.await_close(socket) == :closed
      end

      socket = HTTPWire.open_http1(port)

      for attempt <- [:first, :second] do
        {_status, response_headers, _body} = HTTPWire.http1(socket, "POST", "/api/v1/scans", headers, json(@ordinary + 1))
        assert List.keyfind(response_headers, "connection", 0) == nil, "#{attempt}"
      end

      Enum.reduce([json(@definition + 1), ~s({"value":), json(@ordinary + 1)], HTTPWire.open_http2(port), fn body, conn ->
        {conn, {_status, response_headers, _body}} = HTTPWire.http2(conn, "POST", "/api/v1/scans", headers, body)
        assert List.keyfind(response_headers, "connection", 0) == nil
        conn
      end)
    end

    # RFC 2046, section 5.1.1: bytes after the closing boundary belong to the
    # body. The connection stays open only when the body was read to its end.
    test "a multipart upload keeps its connection only when its body was read to its end",
         %{port: port, token: token} do
      complete = @part <> "example\r\n--synthetic--\r\n"

      for {name, content_type, body, open?} <- [
            {"complete", @multipart, complete, true},
            {"short epilogue", @multipart, complete <> "epilogue", true},
            {"epilogue past the budget", @multipart, complete <> :binary.copy("a", 3 * @ordinary), false},
            {"no boundary", "multipart/form-data", @part <> :binary.copy("a", 3 * @ordinary), false}
          ] do
        socket = HTTPWire.open_http1(port)
        headers = [{"authorization", "Bearer " <> token}, {"content-type", content_type}]
        {_status, response_headers, _body} = HTTPWire.http1(socket, "POST", "/api/v2/catalog/packs/import", headers, body)

        if open? do
          assert List.keyfind(response_headers, "connection", 0) == nil, name
          {_status, again, _body} = HTTPWire.http1(socket, "POST", "/api/v2/catalog/packs/import", headers, body)
          assert List.keyfind(again, "connection", 0) == nil, name
        else
          assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}, name
          assert HTTPWire.await_close(socket) == :closed, name
        end
      end
    end
  end

  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})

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
