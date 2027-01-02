defmodule ServiceRadarWebNG.Dashboards.PackagesTest do
  use ServiceRadarWebNG.DataCase, async: false

  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadar.Dashboards.Manifest
  alias ServiceRadar.Dashboards.PackageImport
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Packages
  alias ServiceRadarWebNG.Dashboards.PackagesTest
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.PluginStorageTestClient

  @moduletag :web_ng_shared_fixture_db

  @repo_url "https://github.com/acme/dashboard-demo"
  @renderer "export function mountDashboard(element, host) { element.dataset.dashboard = host.package.name; }"

  def renderer, do: @renderer

  def manifest_json(version \\ "1.0.0", renderer \\ @renderer) do
    Jason.encode!(%{
      "id" => "com.test.imported-github-dashboard",
      "name" => "Imported GitHub Dashboard",
      "version" => version,
      "renderer" => %{
        "kind" => "browser_module",
        "interface_version" => "dashboard-browser-module-v1",
        "artifact" => "dashboards/imported-dashboard.js",
        "sha256" => Storage.sha256(renderer),
        "trust" => "trusted",
        "exports" => ["mountDashboard"]
      },
      "data_frames" => [
        %{
          "id" => "sites",
          "query" => "in:wifi_sites limit:1",
          "encoding" => "json_rows"
        }
      ],
      "capabilities" => ["srql.execute", "map.deck.render", "navigation.open"],
      "settings_schema" => %{},
      "source" => %{"homepage" => "https://github.com/acme/dashboard-demo"}
    })
  end

  defmodule DashboardGitHubClient do
    @moduledoc false

    def fetch_body(url, opts), do: get(url, opts)

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/acme/dashboard-demo/commits/") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{
               "sha" => String.duplicate("b", 40),
               "commit" => %{
                 "verification" => %{
                   "verified" => true,
                   "reason" => "valid",
                   "signer" => %{"login" => "octo"}
                 }
               }
             }
           }}

        String.contains?(url, "api.github.com/repos/acme/dashboard-demo") ->
          {:ok, %Req.Response{status: 200, body: %{"default_branch" => "main"}}}

        String.contains?(url, "raw.githubusercontent.com/acme/dashboard-demo/#{String.duplicate("b", 40)}/dashboard.json") ->
          {:ok, %Req.Response{status: 200, body: Process.get(:github_manifest) || PackagesTest.manifest_json()}}

        String.contains?(
          url,
          "raw.githubusercontent.com/acme/dashboard-demo/#{String.duplicate("b", 40)}/dashboards/imported-dashboard.js"
        ) ->
          {:ok, %Req.Response{status: 200, body: Process.get(:github_renderer) || PackagesTest.renderer()}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end
  end

  setup do
    original_storage = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    original_client = Application.get_env(:serviceradar_web_ng, :github_http_client)
    original_policy = Application.get_env(:serviceradar_web_ng, :plugin_verification)
    original_token = Application.get_env(:serviceradar_web_ng, :github_token)
    # Package blobs always go to the JetStream object store, and the DB lane has
    # no NATS, so blob writes go to the in-memory test client instead.
    store_name = :"sr_dashboard_packages_test_#{System.unique_integer([:positive])}"
    {:ok, _store} = PluginStorageTestClient.start_link(store_name)

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: PluginStorageTestClient,
      test_store: store_name,
      signing_secret: "test-secret"
    )

    Application.put_env(:serviceradar_web_ng, :github_http_client, DashboardGitHubClient)

    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: false,
      allow_unsigned_uploads: true
    )

    on_exit(fn ->
      restore_env(:plugin_storage, original_storage)
      restore_env(:github_http_client, original_client)
      restore_env(:plugin_verification, original_policy)
      restore_env(:github_token, original_token)
    end)

    :ok
  end

  test "import_github persists dashboard package metadata and renderer artifact" do
    assert {:ok, %DashboardPackage{} = package} =
             Dashboards.import_package_github(
               %{
                 source_repo_url: @repo_url,
                 source_commit: "main"
               },
               actor: system_actor()
             )

    assert package.dashboard_id == "com.test.imported-github-dashboard"
    assert package.source_type == :git
    assert package.source_repo_url == @repo_url
    assert package.source_ref == "main"
    assert package.source_manifest_path == "dashboard.json"
    assert package.source_commit == String.duplicate("b", 40)
    assert package.source_metadata["source"] == "github"
    assert package.source_metadata["renderer_path"] == "dashboards/imported-dashboard.js"
    assert package.content_hash == Storage.sha256(@renderer)
    assert package.wasm_object_key == Storage.object_key_for(package)
    assert Storage.blob_exists?(package.wasm_object_key)
    assert {:ok, {:binary, @renderer}} = Storage.fetch_blob(package.wasm_object_key)
  end

  test "import_github refuses new content under an enabled version and accepts it under a higher one" do
    assert {:ok, imported} = import_from_github("1.0.0", @renderer)
    assert {:ok, %DashboardPackage{status: :enabled} = enabled} = Packages.enable(imported.id)

    replacement = "export function mountDashboard(element) { element.textContent = 'replacement'; }"
    original_hash = Storage.sha256(@renderer)

    assert {:error, {:version_already_published, %{version: "1.0.0", existing_content_hash: ^original_hash}}} =
             import_from_github("1.0.0", replacement)

    assert {:ok, stored} = Packages.get(enabled.id)
    assert stored.status == :enabled
    assert stored.content_hash == original_hash
    assert stored.renderer == enabled.renderer
    assert {:ok, {:binary, @renderer}} = Storage.fetch_blob(stored.wasm_object_key)

    assert {:ok, next} = import_from_github("1.0.1", replacement)
    assert next.id != enabled.id
    assert next.status == :staged
    assert next.content_hash == Storage.sha256(replacement)
    assert {:ok, {:binary, ^replacement}} = Storage.fetch_blob(next.wasm_object_key)
    assert {:ok, %DashboardPackage{status: :enabled, content_hash: ^original_hash}} = Packages.get(enabled.id)
  end

  test "idempotent publish repairs a blob missing after the first write fails" do
    PluginStorageTestClient.fail_next_put(:bucket_unavailable)

    assert {:error, :bucket_unavailable} =
             Packages.publish(manifest_json(), @renderer, actor: system_actor())

    assert {:ok, %DashboardPackage{wasm_object_key: nil} = incomplete} =
             Dashboards.get_package_by_manifest_id_or_id("com.test.imported-github-dashboard")

    object_key = Storage.object_key_for(incomplete)
    assert {:error, :not_found} = Storage.fetch_blob(object_key)

    assert {:ok, %{package: repaired, result: :idempotent_noop, blob_repaired: true}} =
             Packages.publish(manifest_json(), @renderer, actor: system_actor())

    assert repaired.id == incomplete.id
    assert repaired.wasm_object_key == object_key
    assert {:ok, {:binary, @renderer}} = Storage.fetch_blob(object_key)

    assert {:ok, %{package: unchanged, result: :idempotent_noop, blob_repaired: false}} =
             Packages.publish(manifest_json(), @renderer, actor: system_actor())

    assert unchanged.id == incomplete.id

    PluginStorageTestClient.fail_next_put(:bucket_unavailable)

    assert {:error, {:partial_commit, :bucket_unavailable, %DashboardPackage{wasm_object_key: nil}}} =
             Packages.publish(manifest_json("1.0.1"), @renderer,
               actor: system_actor(),
               report_partial_commit: true
             )
  end

  test "a new mobile view under a published version is refused, not reported as unchanged" do
    assert {:ok, %{package: published, result: :written}} =
             Packages.publish(manifest_json(), @renderer, actor: system_actor())

    view = %{"version" => 1, "panels" => [%{"title" => "Sites", "visual_type" => "table", "frame" => "sites"}]}
    with_view = manifest_json() |> Jason.decode!() |> Map.put("mobile_view", view)

    assert {:error, {:version_already_published, %{version: "1.0.0"}}} =
             Packages.publish(Jason.encode!(with_view), @renderer, actor: system_actor())

    next = with_view |> Map.put("version", "1.0.1") |> Jason.encode!()

    assert {:ok, %{package: package, result: :written}} = Packages.publish(next, @renderer, actor: system_actor())
    assert package.id != published.id
    assert package.manifest["mobile_view"] == view

    assert {:ok, %{result: :idempotent_noop}} = Packages.publish(next, @renderer, actor: system_actor())
  end

  test "the publish action refuses to replace a verified version's content in the write itself" do
    assert {:ok, %{package: published}} = Packages.publish(manifest_json(), @renderer, actor: system_actor())
    assert published.verification_status == "verified"

    replacement = "export function mountDashboard(element) { element.textContent = 'raced'; }"

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             publish_action(manifest_json("1.0.0", replacement), verification_status: "pending")

    assert Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

    assert {:ok, stored} = Packages.get(published.id)
    assert stored.content_hash == Storage.sha256(@renderer)
    assert stored.renderer == published.renderer
    assert stored.manifest == published.manifest
    assert {:ok, {:binary, @renderer}} = Storage.fetch_blob(stored.wasm_object_key)
  end

  test "the publish action still replaces a version that is staged and not verified" do
    assert {:ok, %{package: pending}} =
             Packages.publish(manifest_json(), @renderer, actor: system_actor(), verification_status: "pending")

    assert pending.status == :staged

    replacement = "export function mountDashboard(element) { element.textContent = 'replaced'; }"

    assert {:ok, %DashboardPackage{} = replaced} =
             publish_action(manifest_json("1.0.0", replacement), verification_status: "pending")

    assert replaced.id == pending.id
    assert replaced.content_hash == Storage.sha256(replacement)
    assert {:ok, %DashboardPackage{content_hash: replaced_hash}} = Packages.get(pending.id)
    assert replaced_hash == Storage.sha256(replacement)
  end

  defp publish_action(manifest_json, opts) do
    {:ok, manifest} = Manifest.from_json(manifest_json)
    {:ok, attrs} = PackageImport.attrs_from_manifest(manifest, opts)

    DashboardPackage
    |> Ash.Changeset.for_create(:publish, attrs)
    |> Ash.create(actor: system_actor())
  end

  # The GitHub client runs in the calling process, so each test serves its own content.
  defp import_from_github(version, renderer) do
    Process.put(:github_manifest, manifest_json(version, renderer))
    Process.put(:github_renderer, renderer)
    Dashboards.import_package_github(%{source_repo_url: @repo_url, source_commit: "main"}, actor: system_actor())
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
