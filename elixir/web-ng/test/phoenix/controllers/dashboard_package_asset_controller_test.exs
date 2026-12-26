defmodule ServiceRadarWebNGWeb.DashboardPackageAssetControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0]

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.PluginStorageTestClient
  alias ServiceRadarWebNG.TestSupport.PublishedMessages

  @moduletag :web_ng_shared_fixture_db

  @renderer "export function mountDashboard() {}"

  setup %{conn: conn} do
    original_storage = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    # Package blobs always go to the JetStream object store, and the DB lane has
    # no NATS, so blob writes go to the in-memory test client instead.
    store_name = :"sr_dashboard_asset_test_#{System.unique_integer([:positive])}"
    {:ok, _store} = PluginStorageTestClient.start_link(store_name)
    user = admin_user_fixture()

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: PluginStorageTestClient,
      test_store: store_name,
      signing_secret: "test-secret"
    )

    on_exit(fn ->
      restore_env(:plugin_storage, original_storage)
    end)

    %{conn: log_in_user(conn, user)}
  end

  test "serves enabled verified browser module renderer artifacts", %{conn: conn} do
    {:ok, package} = import_package("com.test.asset-controller.verified")
    {:ok, package} = Dashboards.enable_package(package.id, scope: nil)
    {:ok, _instance} = enable_public_instance(package)

    conn = get(conn, ~p"/dashboard-packages/#{package.id}/renderer")

    assert response(conn, 200) == @renderer
    assert ["text/javascript" <> _] = get_resp_header(conn, "content-type")
    assert get_resp_header(conn, "etag") == [~s("#{Storage.sha256(@renderer)}")]
    assert ["private, max-age=31536000, immutable"] = get_resp_header(conn, "cache-control")
  end

  test "refuses and audits a stored renderer that does not match the package hash", %{conn: conn} do
    {:ok, package} = import_package("com.test.asset-controller.mismatch")
    {:ok, package} = Dashboards.enable_package(package.id, scope: nil)
    {:ok, _instance} = enable_public_instance(package)
    :ok = Storage.put_blob(package.wasm_object_key, "export function mountOther() {}")
    PublishedMessages.capture()

    conn = get(conn, ~p"/dashboard-packages/#{package.id}/renderer")

    assert response(conn, 404) == "dashboard renderer not found"
    assert audited_reason(package) == "renderer_hash_mismatch"
  end

  test "refuses and audits a renderer whose package has no recorded hash", %{conn: conn} do
    {:ok, package} = import_package("com.test.asset-controller.no-hash")
    {:ok, package} = Dashboards.enable_package(package.id, scope: nil)
    {:ok, _instance} = enable_public_instance(package)

    package
    |> Ash.Changeset.for_update(:update, %{renderer: Map.delete(package.renderer, "sha256")})
    |> Ash.update!(actor: ServiceRadarWebNG.AshTestHelpers.system_actor())

    PublishedMessages.capture()

    conn = get(conn, ~p"/dashboard-packages/#{package.id}/renderer")

    assert response(conn, 404) == "dashboard renderer not found"
    assert audited_reason(package) == "renderer_hash_missing"
  end

  test "does not serve disabled renderer artifacts", %{conn: conn} do
    {:ok, package} = import_package("com.test.asset-controller.disabled")

    conn = get(conn, ~p"/dashboard-packages/#{package.id}/renderer")

    assert response(conn, 404) == "dashboard renderer not found"
  end

  test "does not serve unverified renderer artifacts even when blob exists", %{conn: conn} do
    {:ok, package} =
      import_package("com.test.asset-controller.pending",
        verification_status: "pending",
        verification_error: "signature is pending review"
      )

    {:ok, _package} =
      package
      |> Ash.Changeset.for_update(:enable, %{})
      |> Ash.update()

    conn = get(conn, ~p"/dashboard-packages/#{package.id}/renderer")

    assert response(conn, 404) == "dashboard renderer not found"
  end

  test "withholds the renderer when no instance is viewable", %{conn: conn} do
    {:ok, package} = import_package("com.test.asset-controller.private")
    {:ok, package} = Dashboards.enable_package(package.id, scope: nil)

    {:ok, _instance} =
      Dashboards.create_instance(
        package,
        %{
          name: "Private Asset Dashboard",
          route_slug: "private-asset-#{System.unique_integer([:positive])}",
          enabled: true,
          visibility: :private
        },
        actor: ServiceRadarWebNG.AshTestHelpers.system_actor()
      )

    other = ServiceRadarWebNG.AshTestHelpers.user_fixture()
    actor = ServiceRadarWebNG.AshTestHelpers.system_actor()

    other =
      other
      |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: actor)
      |> Ash.update!()

    conn = conn |> recycle() |> log_in_user(other)
    conn = get(conn, ~p"/dashboard-packages/#{package.id}/renderer")

    assert response(conn, 404) == "dashboard renderer not found"
  end

  defp audited_reason(package) do
    PublishedMessages.receive_audit_record(package.id)["unmapped"]["details"]["reason"]
  end

  defp enable_public_instance(package) do
    Dashboards.create_instance(
      package,
      %{
        name: package.name,
        route_slug: "asset-#{System.unique_integer([:positive])}",
        enabled: true,
        visibility: :public
      },
      actor: ServiceRadarWebNG.AshTestHelpers.system_actor()
    )
  end

  defp import_package(dashboard_id, opts \\ []) do
    Dashboards.import_package_json(manifest_json(dashboard_id), @renderer, Keyword.put(opts, :scope, nil))
  end

  defp manifest_json(dashboard_id) do
    Jason.encode!(%{
      "id" => dashboard_id,
      "name" => "Asset Controller Dashboard",
      "version" => "1.0.0",
      "renderer" => %{
        "kind" => "browser_module",
        "interface_version" => "dashboard-browser-module-v1",
        "artifact" => "renderer.js",
        "sha256" => Storage.sha256(@renderer),
        "trust" => "trusted",
        "exports" => ["mountDashboard"]
      },
      "data_frames" => [
        %{
          "id" => "sites",
          "query" => "in:wifi_sites",
          "encoding" => "json_rows"
        }
      ],
      "capabilities" => ["srql.execute", "navigation.open"],
      "settings_schema" => %{}
    })
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
