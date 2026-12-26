defmodule ServiceRadarWebNGWeb.Api.PluginPackageControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ash.Expr
  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.PluginStorageTestClient
  alias ServiceRadarWebNG.Test.HTTPWire
  alias ServiceRadarWebNG.TestSupport.PublishedMessages

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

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

    socket = ServiceRadarWebNGWeb.Endpoint |> HTTPWire.listen!() |> HTTPWire.open_http1()
    headers = [{"content-type", "application/wasm"}, {"x-serviceradar-plugin-token", token}]

    {status, headers, body} =
      HTTPWire.http1(socket, "PUT", "/api/plugin-packages/#{package.id}/blob", headers, String.duplicate("a", limit + 1))

    assert {status, Jason.decode!(body)["error"]} == {413, "payload_too_large"}
    assert List.keyfind(headers, "connection", 0) == {"connection", "close"}
    assert HTTPWire.await_close(socket) == :closed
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
