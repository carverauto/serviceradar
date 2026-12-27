defmodule ServiceRadarWebNGWeb.Admin.PluginPackageLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import ServiceRadarWebNG.AshTestHelpers,
    only: [
      actor_for_user: 1,
      admin_user_fixture: 0,
      gateway_fixture: 1,
      agent_fixture: 2,
      system_actor: 0
    ]

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog, as: RBACCatalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginRepository
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Plugins.Assignments
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient
  alias ServiceRadarWebNG.Plugins.FirstPartySyncWorker
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.Plugins.Repositories
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.Plugins.UploadSignature
  alias ServiceRadarWebNGWeb.Plugins.CatalogLive
  alias ServiceRadarWebNGWeb.Plugins.Components
  alias ServiceRadarWebNGWeb.Plugins.InstalledLive
  alias ServiceRadarWebNGWeb.Plugins.ShowLive
  alias ServiceRadarWebNGWeb.Plugins.UpdatesLive
  alias ServiceRadarWebNGWeb.Settings.ShellHook

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @repo_url "https://github.com/carverauto/serviceradar"
  @external_repo_url "https://github.com/carverauto/serviceradar-plugin-example-inventory"
  @per_plugin_repo_url "https://github.com/carverauto/serviceradar-plugin-per-plugin-tags"
  @manifest_yaml """
  id: live-first-party-plugin
  name: Live First-party Plugin
  version: 2.0.0
  entrypoint: run_check
  runtime: wasi-preview1
  outputs: serviceradar.plugin_result.v1
  capabilities:
    - get_config
    - log
  resources:
    requested_cpu_ms: 1000
    requested_memory_mb: 64
  """
  @manifest %{
    "id" => "live-first-party-plugin",
    "name" => "Live First-party Plugin",
    "version" => "2.0.0",
    "entrypoint" => "run_check",
    "runtime" => "wasi-preview1",
    "outputs" => "serviceradar.plugin_result.v1",
    "capabilities" => ["get_config", "log"],
    "resources" => %{"requested_cpu_ms" => 1000, "requested_memory_mb" => 64}
  }
  @wasm "live first-party wasm payload"

  defmodule GitHubReleaseClient do
    @moduledoc false

    alias ServiceRadarWebNGWeb.Admin.PluginPackageLiveTest

    # Production fetches through ServiceRadar.HTTP.EgressClient (`fetch_body/2`);
    # translate that call onto the Req-style `get/2` clauses below. Qualified so
    # the outer ConnCase's imported `Phoenix.ConnTest.get/2` cannot win.
    def fetch_body(url, opts), do: __MODULE__.get(url, opts)

    defp hold_request(url) do
      with pid when is_pid(pid) <- Application.get_env(:serviceradar_web_ng, :plugin_live_test_request_gate),
           true <- String.contains?(url, "/releases?per_page=") do
        Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate)
        send(pid, {:catalog_request_held, self(), url})

        receive do
          :release_catalog_request -> :ok
          :fail_catalog_request -> :not_found
        end
      end
    end

    def get(url, _opts) do
      case Application.get_env(:serviceradar_web_ng, :plugin_live_test_request_recorder) do
        pid when is_pid(pid) -> send(pid, {:catalog_request, url})
        _ -> :ok
      end

      case hold_request(url) do
        :not_found -> {:ok, %Req.Response{status: 404, body: ""}}
        _released_or_not_held -> respond(url)
      end
    end

    defp respond(url) do
      cond do
        String.contains?(
          url,
          "api.github.com/repos/carverauto/serviceradar-plugin-example-inventory/releases?per_page="
        ) ->
          {:ok,
           %Req.Response{
             status: 200,
             body: [PluginPackageLiveTest.external_release()]
           }}

        String.contains?(
          url,
          "api.github.com/repos/carverauto/serviceradar-plugin-example-inventory/releases/tags/v2.0.0"
        ) ->
          {:ok, %Req.Response{status: 200, body: PluginPackageLiveTest.external_release()}}

        String.contains?(
          url,
          "api.github.com/repos/carverauto/serviceradar-plugin-per-plugin-tags/releases?per_page="
        ) ->
          {:ok,
           %Req.Response{
             status: 200,
             body: PluginPackageLiveTest.per_plugin_releases()
           }}

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases?per_page=") ->
          {:ok,
           %Req.Response{
             status: 200,
             body:
               Application.get_env(:serviceradar_web_ng, :plugin_live_test_releases, [
                 PluginPackageLiveTest.release(),
                 PluginPackageLiveTest.old_release()
               ])
           }}

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases/tags/v2.0.0") ->
          {:ok, %Req.Response{status: 200, body: PluginPackageLiveTest.release()}}

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases/tags/v1.0.0") ->
          {:ok, %Req.Response{status: 200, body: PluginPackageLiveTest.old_release()}}

        String.ends_with?(url, "/serviceradar-plugin-example-inventory/releases/download/v2.0.0/custom-index.json") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PluginPackageLiveTest.external_index())}}

        String.ends_with?(url, "/v1.0.0/serviceradar-wasm-plugin-index.json") and
            Application.get_env(:serviceradar_web_ng, :plugin_live_test_old_index) == :unavailable ->
          {:ok, %Req.Response{status: 404, body: ""}}

        String.ends_with?(url, "/serviceradar/releases/download/v2.0.0/serviceradar-wasm-plugin-index.json") and
            Application.get_env(:serviceradar_web_ng, :plugin_live_test_index) == :unavailable ->
          {:ok, %Req.Response{status: 404, body: ""}}

        String.ends_with?(url, "/serviceradar-wasm-plugin-index.json") ->
          body =
            cond do
              String.contains?(url, "serviceradar-plugin-example-inventory") ->
                PluginPackageLiveTest.external_index()

              String.contains?(url, "/alpha-sensor-v0.1.0/") ->
                PluginPackageLiveTest.per_plugin_index("alpha-sensor", "Alpha Sensor", "0.1.0")

              String.contains?(url, "/beta-sensor-v0.2.0/") ->
                PluginPackageLiveTest.per_plugin_index("beta-sensor", "Beta Sensor", "0.2.0")

              String.contains?(url, "/v1.0.0/") ->
                Application.get_env(
                  :serviceradar_web_ng,
                  :plugin_live_test_old_index,
                  PluginPackageLiveTest.old_index()
                )

              true ->
                Application.get_env(
                  :serviceradar_web_ng,
                  :plugin_live_test_index,
                  PluginPackageLiveTest.index()
                )
            end

          {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}

        String.ends_with?(url, "/live-first-party-plugin.zip") ->
          {:ok, %Req.Response{status: 200, body: PluginPackageLiveTest.bundle()}}

        String.ends_with?(url, "/live-first-party-plugin.upload-signature.json") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(PluginPackageLiveTest.upload_signature())
           }}

        String.ends_with?(url, "/live-twin-plugin.zip") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Application.fetch_env!(:serviceradar_web_ng, :plugin_live_test_twin_bundle)
           }}

        String.ends_with?(url, "/live-twin-plugin.upload-signature.json") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(Application.fetch_env!(:serviceradar_web_ng, :plugin_live_test_twin_signature))
           }}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end
  end

  setup_all do
    original_join_process_registry =
      Application.get_env(:serviceradar_core, :join_process_registry)

    Application.put_env(:serviceradar_core, :join_process_registry, true)
    {:ok, _apps} = Application.ensure_all_started(:horde)

    if is_nil(Process.whereis(ProcessRegistry.registry_name())) do
      Enum.each(ProcessRegistry.child_specs(), &start_supervised!/1)
    end

    on_exit(fn ->
      if is_nil(original_join_process_registry) do
        Application.delete_env(:serviceradar_core, :join_process_registry)
      else
        Application.put_env(
          :serviceradar_core,
          :join_process_registry,
          original_join_process_registry
        )
      end
    end)

    :ok
  end

  setup %{conn: conn} do
    original_policy = Application.get_env(:serviceradar_web_ng, :plugin_verification)

    original_client =
      Application.get_env(:serviceradar_web_ng, :first_party_plugin_import_http_client)

    original_import_config = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import)
    original_storage = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    original_artifact_upload = Application.get_env(:serviceradar_web_ng, :plugin_artifact_upload)
    original_bundle = Application.get_env(:serviceradar_web_ng, :plugin_live_test_bundle)
    original_signature = Application.get_env(:serviceradar_web_ng, :plugin_live_test_signature)
    original_index = Application.get_env(:serviceradar_web_ng, :plugin_live_test_index)
    original_old_index = Application.get_env(:serviceradar_web_ng, :plugin_live_test_old_index)
    original_recorder = Application.get_env(:serviceradar_web_ng, :plugin_live_test_request_recorder)

    store_name = :"sr_plugin_live_test_#{System.unique_integer([:positive])}"
    {:ok, _store} = ServiceRadarWebNG.PluginStorageTestClient.start_link(store_name)

    {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)

    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: false,
      allow_unsigned_uploads: false,
      trusted_upload_signing_keys: %{"live-test" => Base.encode64(public_key)}
    )

    # The catalog reads repository records, not config. The migration-seeded
    # built-in row carries the production signing key, which cannot verify this
    # suite's bundles, and the shared fixture database is not guaranteed to hold
    # it at all; own the default row for the sandboxed duration of each test.
    put_builtin_repository!(Base.encode64(public_key))

    Application.put_env(
      :serviceradar_web_ng,
      :first_party_plugin_import_http_client,
      GitHubReleaseClient
    )

    Application.put_env(:serviceradar_web_ng, :first_party_plugin_import,
      repo_url: @repo_url,
      index_asset_name: "serviceradar-wasm-plugin-index.json",
      auto_sync_enabled: false,
      sync_release_limit: 10
    )

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: ServiceRadarWebNG.PluginStorageTestClient,
      test_store: store_name,
      signing_secret: "test-secret"
    )

    # First-party imports mirror artifacts to datasvc in production. This focused
    # LiveView suite uses an in-memory plugin storage backend, so make the
    # cross-service mirror explicit and deterministic instead of attempting a
    # direct gRPC connection when datasvc is intentionally absent.
    Application.put_env(:serviceradar_web_ng, :plugin_artifact_upload, fn _metadata, _payload, _opts ->
      {:ok, :test_mirror}
    end)

    Process.put(:live_first_party_private_key, private_key)
    Process.put(:live_first_party_bundle, nil)
    Process.put(:live_first_party_signature, nil)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_bundle, bundle())
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_signature, upload_signature())

    user = admin_user_fixture()

    on_exit(fn ->
      restore_env(:plugin_verification, original_policy)
      restore_env(:first_party_plugin_import_http_client, original_client)
      restore_env(:first_party_plugin_import, original_import_config)
      restore_env(:plugin_storage, original_storage)
      restore_env(:plugin_artifact_upload, original_artifact_upload)
      restore_env(:plugin_live_test_bundle, original_bundle)
      restore_env(:plugin_live_test_signature, original_signature)
      restore_env(:plugin_live_test_index, original_index)
      restore_env(:plugin_live_test_old_index, original_old_index)
      restore_env(:plugin_live_test_request_recorder, original_recorder)
    end)

    %{conn: log_in_user(conn, user), actor: actor_for_user(user), user: user}
  end

  test "syncs the first-party plugin catalog", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/admin/plugins/catalog")

    assert html =~ "Plugin catalog"
    refute html =~ "Live First-party Plugin"

    lv
    |> element("button[phx-click='sync_first_party_catalog']")
    |> render_click()

    render_async(lv)
    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ "Live First-party Plugin"
    assert html =~ "live-first-party-plugin"
    assert html =~ "import-ready"
  end

  test "loads and imports a signed catalog from a trusted external repository", %{
    conn: conn,
    actor: actor
  } do
    # The catalog picker selects a registered repository by id; the row must
    # carry this suite's "live-test" signing key or the import below fails
    # trust verification.
    %{"live-test" => public_key} =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    repository =
      PluginRepository
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "external",
          repo_url: @external_repo_url,
          index_asset_name: "serviceradar-wasm-plugin-index.json",
          signing_key_id: "live-test",
          signing_public_key: public_key,
          enabled: true
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)
    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ @external_repo_url
    assert html =~ "Live First-party Plugin"

    lv
    |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']")
    |> render_click()

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.source_type == :first_party
    assert package.source_repo_url == @external_repo_url
    assert package.source_release_tag == "v2.0.0"
  end

  test "an individual catalog import verifies against the selected repository's own key", %{
    conn: conn,
    actor: actor
  } do
    repository = create_repository!("external", @external_repo_url)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)

    html =
      lv
      |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']")
      |> render_click()

    assert html =~ "First-party import failed"
    assert [] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
  end

  test "Import All verifies against the selected repository's own key", %{conn: conn, actor: actor} do
    repository = create_repository!("external", @external_repo_url)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)
    render_click(lv, "import_first_party_catalog", %{})
    html = render_async(lv, 5_000)

    assert html =~ "0 imported"
    assert html =~ "1 failed"
    assert [] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
  end

  test "Import All imports with a key only the selected repository trusts", %{conn: conn, actor: actor} do
    %{"live-test" => public_key} =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    config = Application.fetch_env!(:serviceradar_web_ng, :plugin_verification)

    Application.put_env(
      :serviceradar_web_ng,
      :plugin_verification,
      Keyword.put(config, :trusted_upload_signing_keys, %{})
    )

    repository =
      PluginRepository
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "external",
          repo_url: @external_repo_url,
          index_asset_name: "serviceradar-wasm-plugin-index.json",
          signing_key_id: "live-test",
          signing_public_key: public_key,
          enabled: true
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)
    render_click(lv, "import_first_party_catalog", %{})
    html = render_async(lv, 5_000)

    assert html =~ "1 imported, 0 skipped"
    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.source_repo_url == @external_repo_url
  end

  test "catalog imports verify with the repository's signing key as stored at the click", %{conn: conn, actor: actor} do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)
    {other_key, _private_key} = :crypto.generate_key(:eddsa, :ed25519)

    repository
    |> Ash.Changeset.for_update(:update, %{signing_public_key: Base.encode64(other_key)}, actor: system_actor())
    |> Ash.update!()

    assert lv |> element(import_button) |> render_click() =~ "First-party import failed"

    render_click(lv, "import_first_party_catalog", %{})
    html = render_async(lv, 5_000)
    assert html =~ "0 imported"
    assert html =~ "1 failed"
    assert [] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
  end

  test "a catalog refresh reads the repository as it is stored at the refresh", %{conn: conn} do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    repository
    |> Ash.Changeset.for_update(:update, %{index_asset_name: "renamed-plugin-index.json"}, actor: system_actor())
    |> Ash.update!()

    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()
    render_async(lv, 5_000)

    refute has_element?(lv, import_button)
  end

  test "a catalog refresh shows and matches the repository's address as it is stored", %{conn: conn, actor: actor} do
    _imported = create_catalog_package!(actor, "alpha-sensor-v0.1.0", "alpha-sensor", "0.1.0", @per_plugin_repo_url)
    repository = create_live_test_key_repository!()
    {lv, _import_button} = render_repository_catalog(conn, repository)

    repository
    |> Ash.Changeset.for_update(:update, %{repo_url: @per_plugin_repo_url}, actor: system_actor())
    |> Ash.update!()

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_recorder, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()
    html = render_async(lv, 5_000)

    assert_received {:catalog_request, url}
    assert url =~ "carverauto/serviceradar-plugin-per-plugin-tags"
    assert html =~ "(#{@per_plugin_repo_url})"
    refute html =~ "(#{@external_repo_url})"
    refute has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='alpha-sensor']")
    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")
  end

  test "catalog imports from a repository disabled after the page rendered import nothing", %{
    conn: conn,
    actor: actor
  } do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    repository
    |> Ash.Changeset.for_update(:disable, %{}, actor: system_actor())
    |> Ash.update!()

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_recorder, self())

    assert lv |> element(import_button) |> render_click() =~ "First-party import failed"
    assert render_click(lv, "import_first_party_catalog", %{}) =~ "First-party catalog import failed"
    render_async(lv, 5_000)

    refute Enum.any?(unread_catalog_requests(), &(&1 =~ "serviceradar-plugin-example-inventory"))
    assert [] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
  end

  test "a catalog load that finishes after its repository was disabled elsewhere does not show that repository", %{
    conn: conn
  } do
    repository = create_live_test_key_repository!()
    {lv, _import_button} = render_repository_catalog(conn, repository)

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

    stub =
      receive do
        {:catalog_request_held, pid, _url} -> pid
      end

    repository
    |> Ash.Changeset.for_update(:disable, %{}, actor: system_actor())
    |> Ash.update!()

    send(stub, :release_catalog_request)
    html = render_async(lv, 5_000)

    refute html =~ "(#{@external_repo_url})"
    refute has_element?(lv, "#plugin-repository-select option[value='#{repository.id}']")
  end

  test "a catalog load that finishes after its repository's source changed elsewhere shows the new source's entries", %{
    conn: conn
  } do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

    stub =
      receive do
        {:catalog_request_held, pid, _url} -> pid
      end

    repository
    |> Ash.Changeset.for_update(:update, %{repo_url: @per_plugin_repo_url}, actor: system_actor())
    |> Ash.update!()

    send(stub, :release_catalog_request)
    render_async(lv, 5_000)
    html = render_async(lv, 5_000)

    assert html =~ "(#{@per_plugin_repo_url})"
    refute has_element?(lv, import_button)
    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")
  end

  test "a catalog load that fails after its repository's source changed elsewhere shows no error and loads the new source",
       %{
         conn: conn
       } do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

    stub =
      receive do
        {:catalog_request_held, pid, _url} -> pid
      end

    repository
    |> Ash.Changeset.for_update(:update, %{repo_url: @per_plugin_repo_url}, actor: system_actor())
    |> Ash.update!()

    send(stub, :fail_catalog_request)
    render_async(lv, 5_000)
    html = render_async(lv, 5_000)

    refute html =~ "Repository or releases not found"
    assert html =~ "(#{@per_plugin_repo_url})"
    refute has_element?(lv, import_button)
    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")
  end

  test "a catalog load started after its repository's source changed elsewhere requests and reports the new source", %{
    conn: conn
  } do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    repository
    |> Ash.Changeset.for_update(:update, %{repo_url: @per_plugin_repo_url}, actor: system_actor())
    |> Ash.update!()

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_recorder, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

    {stub, url} =
      receive do
        {:catalog_request_held, pid, url} -> {pid, url}
      end

    assert url =~ "carverauto/serviceradar-plugin-per-plugin-tags/releases?per_page="
    assert_catalog_cleared_for_new_source(lv, import_button)
    assert_received {:catalog_request, ^url}

    send(stub, :fail_catalog_request)
    html = render_async(lv, 5_000)

    assert html =~ "Repository or releases not found"
    assert html =~ "(#{@per_plugin_repo_url})"
    refute has_element?(lv, import_button)
    refute Enum.any?(unread_catalog_requests(), &(&1 =~ "/releases?per_page="))
  end

  test "a catalog load whose repository's source changed back while it was open shows the current source", %{
    conn: conn
  } do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    repository =
      repository
      |> Ash.Changeset.for_update(:update, %{repo_url: @per_plugin_repo_url}, actor: system_actor())
      |> Ash.update!()

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

    {stub, url} =
      receive do
        {:catalog_request_held, pid, url} -> {pid, url}
      end

    assert url =~ "carverauto/serviceradar-plugin-per-plugin-tags/releases?per_page="
    assert_catalog_cleared_for_new_source(lv, import_button)

    repository
    |> Ash.Changeset.for_update(:update, %{repo_url: @external_repo_url}, actor: system_actor())
    |> Ash.update!()

    send(stub, :fail_catalog_request)
    render_async(lv, 5_000)
    html = render_async(lv, 5_000)

    refute html =~ "Repository or releases not found"
    assert html =~ "(#{@external_repo_url})"
    assert has_element?(lv, import_button)
    refute has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")
  end

  test "selecting another repository shows none of the previous repository's catalog while its request is open", %{
    conn: conn
  } do
    repository = create_live_test_key_repository!()

    other =
      create_live_test_key_repository!("serviceradar-wasm-plugin-index.json", %{
        name: "per-plugin",
        repo_url: @per_plugin_repo_url
      })

    {lv, import_button} = render_repository_catalog(conn, repository)

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => other.id})
    |> render_change()

    {stub, url} =
      receive do
        {:catalog_request_held, pid, url} -> {pid, url}
      end

    assert url =~ "carverauto/serviceradar-plugin-per-plugin-tags/releases?per_page="
    assert_catalog_cleared_for_new_source(lv, import_button)

    send(stub, :release_catalog_request)
    render_async(lv, 5_000)

    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")
    refute has_element?(lv, import_button)
  end

  test "a catalog load that fails while its repository's source is unchanged shows the error", %{conn: conn} do
    repository = create_live_test_key_repository!()
    {lv, import_button} = render_repository_catalog(conn, repository)

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

    stub =
      receive do
        {:catalog_request_held, pid, _url} -> pid
      end

    assert render(lv) =~ "(#{@external_repo_url})"
    assert has_element?(lv, import_button)
    assert has_element?(lv, "#select-plugin-release-form option[value='v2.0.0']")

    send(stub, :fail_catalog_request)
    html = render_async(lv, 5_000)

    assert html =~ "Repository or releases not found"
    assert html =~ "(#{@external_repo_url})"
    refute has_element?(lv, import_button)
  end

  for stored_release <- ["v1.0.0", "v2.0.0"] do
    @stored_release stored_release
    test "Import All skips a package whose bytes an upload replaced (stored from #{stored_release})", %{
      conn: conn,
      actor: actor
    } do
      package = create_catalog_package!(actor, @stored_release, "live-first-party-plugin", "2.0.0")
      assert {:ok, replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)

      {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
      render_async(lv)
      render_click(lv, "import_first_party_catalog", %{})
      html = render_async(lv, 5_000)

      assert html =~ "0 imported, 0 skipped (already imported), 1 kept (replaced by upload)"
      current = Ash.get!(PluginPackage, package.id, actor: actor)
      assert current.status == :staged
      assert current.source_release_tag == @stored_release
      assert current.content_hash == replaced.content_hash
      assert current.verification_status == "replaced_by_upload"
      assert {:ok, {:binary, "replacement wasm payload"}} = Storage.fetch_blob(current.wasm_object_key)
    end
  end

  test "Import All counts a package an upload replaced under an earlier release as kept, not pending", %{
    conn: conn,
    actor: actor
  } do
    replaced = create_replaced_catalog_package!(actor)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index_with_replaced_entry(true))

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    import_all = "button[phx-click='import_first_party_catalog']"
    assert lv |> element(import_all) |> render() =~ "Import All (1)"
    refute has_element?(lv, import_all <> "[disabled]")

    lv |> element(import_all) |> render_click()
    html = render_async(lv, 5_000)

    assert html =~ "1 imported, 0 skipped (already imported), 1 kept (replaced by upload)"
    assert has_element?(lv, import_all <> "[disabled]")
    assert lv |> element(import_all) |> render() =~ "1 of 2 imported"
    assert [%{source_release_tag: "v2.0.0"}] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)

    current = Ash.get!(PluginPackage, replaced.id, actor: actor)
    assert current.source_release_tag == "v1.0.0"
    assert current.verification_status == "replaced_by_upload"
  end

  test "the catalog reports that the import state could not be loaded and offers no import", %{
    conn: conn,
    actor: actor
  } do
    assert {:ok, _summary} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    unreadable =
      index()["plugins"]
      |> hd()
      |> Map.put("plugin_id", "live-\u0000unreadable-plugin")

    Application.put_env(
      :serviceradar_web_ng,
      :plugin_live_test_index,
      %{"schema_version" => 1, "plugins" => index()["plugins"] ++ [unreadable]}
    )

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    assert html =~ "The import state of the catalog entries could not be loaded; reload the page."
    assert has_element?(lv, "#plugin-catalog-import-state-error")
    refute has_element?(lv, "button[phx-click='import_first_party_plugin']")
    refute lv |> element("button[phx-click='import_first_party_catalog']") |> render() =~ ~r/Import All \(\d+\)/
    refute lv |> element("button[phx-click='import_first_party_catalog']") |> render() =~ "imported"
    refute html =~ "Showing "
    refute html =~ "No plugins found for this release"
    refute has_element?(lv, "#plugin-catalog table")
    assert render(lv) =~ "Plugin catalog"

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index())
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    refute html =~ "The import state of the catalog entries could not be loaded"
    assert html =~ "Showing 1 first-party plugin entry(s) from release v2.0.0."
    assert lv |> element("button[phx-click='import_first_party_catalog']") |> render() =~ "All 1 imported"
  end

  test "a catalog reload whose import-state lookup fails shows no rows until the lookup works again", %{
    conn: conn,
    actor: actor
  } do
    _listed = create_catalog_package!(actor, "v2.0.0", "live-listed-plugin", "1.0.0")
    {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: actor)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)
    assert has_element?(lv, "#plugin-catalog", "live-listed-plugin")

    _added = create_catalog_package!(actor, "v2.0.0", "live-added-plugin", "1.0.0")

    unreadable = index()["plugins"] |> hd() |> Map.put("plugin_id", "live-\u0000unreadable-plugin")

    Application.put_env(
      :serviceradar_web_ng,
      :plugin_live_test_index,
      %{"schema_version" => 1, "plugins" => index()["plugins"] ++ [unreadable]}
    )

    select_repository = fn ->
      lv
      |> element("#select-first-party-repository-form")
      |> render_change(%{"repository_id" => repository.id})

      render_async(lv)
    end

    html = select_repository.()
    assert html =~ "The import state of the catalog entries could not be loaded; reload the page."
    refute has_element?(lv, "#plugin-catalog table")
    refute html =~ "Showing "

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index())
    html = select_repository.()
    refute html =~ "The import state of the catalog entries could not be loaded"
    assert has_element?(lv, "#plugin-catalog", "live-added-plugin")
  end

  test "Import All reports an identical bundle stored under another repository as its own category", %{
    conn: conn,
    actor: actor
  } do
    store_foreign_copy_of_catalog_entry!(actor)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()
    html = render_async(lv, 5_000)

    assert html =~ "1 imported, 0 skipped (already imported), 1 already stored under another repository."
  end

  test "the last sync line reports an identical bundle stored under another repository as its own category", %{
    conn: conn,
    actor: actor
  } do
    store_foreign_copy_of_catalog_entry!(actor)
    system_actor = SystemActor.system(:first_party_plugin_sync)
    {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: system_actor)

    assert {:ok, summary} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    repository
    |> Ash.Changeset.for_update(
      :record_sync_success,
      %{last_sync_summary: FirstPartySyncWorker.sync_summary(summary, "v2.0.0", repository)},
      actor: system_actor
    )
    |> Ash.update!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    assert html =~ "Last sync: ok - 1 imported, 0 skipped (already imported), 1 already stored under another repository"
  end

  test "Import All starts disabled when the only catalog entry is a package an upload replaced", %{
    conn: conn,
    actor: actor
  } do
    _replaced = create_replaced_catalog_package!(actor)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index_with_replaced_entry(false))

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    assert has_element?(lv, "button[phx-click='import_first_party_catalog'][disabled]")
    assert lv |> element("button[phx-click='import_first_party_catalog']") |> render() =~ "Import All"
  end

  test "Import All stays disabled for a replaced package older than the package list's default window", %{
    conn: conn,
    actor: actor
  } do
    replaced = create_replaced_catalog_package!(actor)

    for patch <- 1..Packages.default_list_limit() do
      create_catalog_package!(actor, "v2.0.0", "live-window-filler", "0.0.#{patch}", @external_repo_url)
    end

    refute Enum.any?(Packages.list(%{}, actor: actor), &(&1.id == replaced.id))
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index_with_replaced_entry(false))

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    assert has_element?(lv, "button[phx-click='import_first_party_catalog'][disabled]")
  end

  test "a catalog refresh shows a package replaced elsewhere as restorable", %{conn: conn, actor: actor} do
    package = create_catalog_package!(actor, "v2.0.0", "live-first-party-plugin", "2.0.0")

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    import_button = "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"
    import_all = "button[phx-click='import_first_party_catalog']"
    refute has_element?(lv, import_button)
    assert lv |> element(import_all) |> render() =~ "All 1 imported"

    assert {:ok, _replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)

    lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()
    render_async(lv, 5_000)

    assert has_element?(lv, import_button)
    refute lv |> element(import_all) |> render() =~ "imported"
  end

  test "a repository tagging one release per plugin shows all of its plugins", %{conn: conn} do
    # Every tag here is per-plugin (`alpha-sensor-v0.1.0`), so none matches the
    # first-party `vX.Y.Z` shape. Filtering the release options by that shape
    # discarded them all, the selector fell back to an imported package's tag
    # from a different repository, and the catalog then filtered its own entries
    # against that foreign tag and reported finding nothing.
    repository = create_repository!("per-plugin", @per_plugin_repo_url)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)
    html = lv |> element("#plugin-catalog") |> render()

    refute html =~ "no import-ready plugin entries were found"
    assert html =~ "Alpha Sensor"
    assert html =~ "Beta Sensor"
    assert html =~ "All releases"
  end

  test "a repository's catalog does not show packages imported from another repository", %{
    conn: conn
  } do
    unique = System.unique_integer([:positive])
    repository = create_repository!("per-plugin", @per_plugin_repo_url)

    # Imported from the built-in ServiceRadar repository, not from the
    # per-plugin one being browsed. With "All releases" selected, a release-tag
    # comparison alone no longer excludes it -- only its origin does.
    create_catalog_package!(
      system_actor(),
      "v2.0.0",
      "foreign-imported-plugin-#{unique}",
      "2.0.0",
      @repo_url
    )

    # The built-in repository also published alpha-sensor 0.1.0 under the same
    # release tag, and that one was imported. It is not this repository's import.
    same_coordinates =
      create_catalog_package!(system_actor(), "alpha-sensor-v0.1.0", "alpha-sensor", "0.1.0", @repo_url)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)
    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ "Alpha Sensor"
    refute html =~ "foreign-imported-plugin-#{unique}"
    refute has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='alpha-sensor']")
    assert html =~ "already stored"
    refute html =~ same_coordinates.id
    assert lv |> element("button[phx-click='import_first_party_catalog']") |> render() =~ "Import All (1)"
  end

  test "plugin catalog defaults to latest official release and can select older releases", %{
    conn: conn
  } do
    unique = System.unique_integer([:positive])
    create_catalog_package!(system_actor(), "v2.0.0", "live-imported-plugin-#{unique}", "2.0.0")

    create_catalog_package!(
      system_actor(),
      "sha-#{unique}",
      "non-release-plugin-#{unique}",
      "2.0.0"
    )

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> element("button[phx-click='sync_first_party_catalog']")
    |> render_click()

    render_async(lv)
    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ "Showing 2 first-party plugin entry(s) from release v2.0.0"
    assert html =~ "Live First-party Plugin"
    assert html =~ "Live live-imported-plugin-#{unique}"
    assert html =~ "v2.0.0"
    refute html =~ "Old First-party Plugin"
    refute html =~ "sha-#{unique}"
    refute html =~ "non-release-plugin-#{unique}"

    lv
    |> form("form[phx-change='select_first_party_release']", %{release_tag: "v1.0.0"})
    |> render_change()

    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ "Old First-party Plugin"
    assert html =~ "v1.0.0"
    refute html =~ "Live First-party Plugin"
    refute html =~ "Live live-imported-plugin-#{unique}"
  end

  # request, stored package release, what the refresh returns, release selected after it.
  for {request, stored, refresh, selected_after} <- [
        {"v1.0.0", nil, :fails, nil},
        {"v1.0.0", "v1.0.0", :fails, "v1.0.0"},
        {"v1.0.0", "v2.0.0", :fails, "v2.0.0"},
        {"v1.0.0", nil, :older_index_fails, "v2.0.0"},
        {"v1.0.0", nil, :newer_index_fails, "v1.0.0"},
        {"v1.0.0", nil, :still_offered, "v1.0.0"},
        {"v1.0.0", nil, :no_longer_offered, "v2.0.0"},
        {:all_releases, nil, :fails, nil},
        {:all_releases, "v2.0.0", :fails, "v2.0.0"},
        {:all_releases, nil, :older_index_fails, "v2.0.0"},
        {:all_releases, nil, :newer_index_fails, "v1.0.0"},
        {:all_releases, nil, :still_offered, :all_releases},
        {:all_releases, nil, :no_longer_offered, "v2.0.0"}
      ] do
    test "a request for #{request} with #{stored || "no"} stored package after a refresh that #{refresh}", %{conn: conn} do
      all_releases = FirstPartyReleaseClient.admin_all_releases_sentinel()
      tag = fn value -> if value == :all_releases, do: all_releases, else: value end
      requested = tag.(unquote(request))
      selected_after = tag.(unquote(selected_after))
      refresh = unquote(refresh)
      put_older_release_twin!()
      older_index = Application.get_env(:serviceradar_web_ng, :plugin_live_test_old_index)
      on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_releases) end)

      stored = unquote(stored)

      if stored do
        create_catalog_package!(system_actor(), stored, "live-stored-#{System.unique_integer([:positive])}", "1.0.0")
      end

      {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
      render_async(lv)

      lv
      |> form("form[phx-change='select_first_party_release']", %{release_tag: requested})
      |> render_change()

      assert has_element?(lv, "#select-plugin-release-form option[value='#{requested}'][selected]")

      case refresh do
        :fails ->
          on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
          Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())

        :older_index_fails ->
          Application.put_env(:serviceradar_web_ng, :plugin_live_test_old_index, :unavailable)

        :newer_index_fails ->
          Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, :unavailable)

        :still_offered ->
          :ok

        :no_longer_offered ->
          Application.put_env(:serviceradar_web_ng, :plugin_live_test_releases, [release()])
      end

      lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()

      if refresh == :fails do
        receive do
          {:catalog_request_held, stub, _url} -> send(stub, :fail_catalog_request)
        end
      end

      render_async(lv, 5_000)

      if selected_after do
        assert has_element?(lv, "#select-plugin-release-form option[value='#{selected_after}'][selected]")
      else
        refute has_element?(lv, "#select-plugin-release-form option[selected]")
      end

      Application.put_env(:serviceradar_web_ng, :plugin_live_test_old_index, older_index)
      Application.delete_env(:serviceradar_web_ng, :plugin_live_test_index)
      Application.delete_env(:serviceradar_web_ng, :plugin_live_test_releases)

      lv |> element("button[phx-click='sync_first_party_catalog']") |> render_click()
      html = render_async(lv, 5_000)
      refute html =~ "Repository or releases not found"

      shown = if refresh == :no_longer_offered, do: "v2.0.0", else: requested
      assert has_element?(lv, "#select-plugin-release-form option[value='#{shown}'][selected]")

      lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()
      imported_html = render_async(lv, 5_000)

      twin = Packages.list(%{"plugin_id" => "live-twin-plugin"}, actor: system_actor())
      newer = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: system_actor())

      case shown do
        "v2.0.0" ->
          assert twin == []
          assert [%{source_release_tag: "v2.0.0"}] = newer

        "v1.0.0" ->
          assert [%{source_release_tag: "v1.0.0"}] = twin
          assert newer == []

        ^all_releases ->
          assert imported_html =~ "Import finished for all releases: 2 imported"
          assert [%{source_release_tag: "v1.0.0"}] = twin
          assert [%{source_release_tag: "v2.0.0"}] = newer
      end
    end
  end

  test "Import All of all releases reports a displayed entry its listing no longer offers", %{conn: conn} do
    all_releases = FirstPartyReleaseClient.admin_all_releases_sentinel()
    put_older_release_twin!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    lv
    |> form("form[phx-change='select_first_party_release']", %{release_tag: all_releases})
    |> render_change()

    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-twin-plugin']")

    assert has_element?(
             lv,
             "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"
           )

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_old_index, :unavailable)
    lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()
    html = render_async(lv, 5_000)

    assert html =~ "Import finished for all releases: 1 imported"
    assert html =~ "1 failed (live-twin-plugin 2.0.0: the repository did not list it this time)"

    assert [%{source_release_tag: "v2.0.0"}] =
             Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: system_actor())

    assert [] = Packages.list(%{"plugin_id" => "live-twin-plugin"}, actor: system_actor())
  end

  test "an import's completion message names the release it imported, not the one selected since", %{conn: conn} do
    all_releases = FirstPartyReleaseClient.admin_all_releases_sentinel()
    put_older_release_twin!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    lv
    |> form("form[phx-change='select_first_party_release']", %{release_tag: all_releases})
    |> render_change()

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()

    stub =
      receive do
        {:catalog_request_held, pid, _url} -> pid
      end

    lv
    |> form("form[phx-change='select_first_party_release']", %{release_tag: "v2.0.0"})
    |> render_change()

    assert has_element?(lv, "#select-plugin-release-form option[value='v2.0.0'][selected]")

    send(stub, :release_catalog_request)
    html = render_async(lv, 5_000)

    assert html =~ "Import finished for all releases: 2 imported"
    refute html =~ "Import finished for v2.0.0"
    assert has_element?(lv, "#select-plugin-release-form option[value='v2.0.0'][selected]")
  end

  test "saving a new name for the selected repository keeps the requested release", %{conn: conn} do
    repository =
      create_live_test_key_repository!("serviceradar-wasm-plugin-index.json", %{repo_url: @per_plugin_repo_url})

    lv = render_per_plugin_release_request(conn, repository)

    render_click(lv, "open_repository_modal", %{"id" => repository.id})
    lv |> form("#plugin-repository-form", %{"repository" => %{"name" => "renamed"}}) |> render_submit()
    render_async(lv, 5_000)

    assert has_element?(lv, "#select-plugin-release-form option[value='beta-sensor-v0.2.0'][selected]")
    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")
    refute has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='alpha-sensor']")
  end

  test "saving a new address for the selected repository clears the requested release", %{conn: conn} do
    repository =
      create_live_test_key_repository!("serviceradar-wasm-plugin-index.json", %{repo_url: @per_plugin_repo_url})

    lv = render_per_plugin_release_request(conn, repository)

    on_exit(fn -> Application.delete_env(:serviceradar_web_ng, :plugin_live_test_request_gate) end)
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_gate, self())
    render_click(lv, "open_repository_modal", %{"id" => repository.id})
    lv |> form("#plugin-repository-form", %{"repository" => %{"repo_url" => @external_repo_url}}) |> render_submit()

    stub =
      receive do
        {:catalog_request_held, pid, url} ->
          assert url =~ "carverauto/serviceradar-plugin-example-inventory"
          pid
      end

    render_click(lv, "open_repository_modal", %{"id" => repository.id})
    lv |> form("#plugin-repository-form", %{"repository" => %{"repo_url" => @per_plugin_repo_url}}) |> render_submit()
    send(stub, :release_catalog_request)
    render_async(lv, 5_000)

    all_releases = FirstPartyReleaseClient.admin_all_releases_sentinel()
    assert has_element?(lv, "#select-plugin-release-form option[value='#{all_releases}'][selected]")
    refute has_element?(lv, "#select-plugin-release-form option[value='beta-sensor-v0.2.0'][selected]")
    assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='alpha-sensor']")
  end

  test "the connected catalog load keeps the latest official release selected", %{
    conn: conn,
    actor: actor
  } do
    unique = System.unique_integer([:positive])

    # An imported package from an older release adds its tag to the options;
    # it must not displace the newest release once the catalog arrives.
    create_catalog_package!(actor, "v1.0.0", "connected-mount-import-#{unique}", "1.0.0")

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    assert has_element?(
             lv,
             "#select-plugin-release-form option[value='v2.0.0'][selected]"
           )
  end

  test "catalog rows link imported packages instead of offering their import", %{
    conn: conn,
    actor: actor
  } do
    package =
      create_catalog_package!(actor, "v2.0.0", "live-first-party-plugin", "2.0.0")

    package_path = ~p"/admin/plugins/#{package.id}"
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    assert has_element?(
             lv,
             "#plugin-catalog a[href='#{package_path}']"
           )

    refute has_element?(
             lv,
             "#plugin-catalog button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"
           )
  end

  test "a catalog row whose package lost its verification offers the import again", %{
    conn: conn,
    actor: actor
  } do
    package = create_catalog_package!(actor, "v2.0.0", "live-first-party-plugin", "2.0.0")

    import_button =
      "#plugin-catalog button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"

    {:ok, verified_lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(verified_lv)
    refute has_element?(verified_lv, import_button)

    assert {:ok, _replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)
    _intact = create_catalog_package!(actor, "v2.0.0", "live-intact-plugin", "1.0.0")

    {:ok, replaced_lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(replaced_lv)
    assert has_element?(replaced_lv, import_button)
    assert html =~ "1 of 2 imported"
    refute html =~ "All 1 imported"
  end

  test "a reviewed upload replacement from another release is kept and not offered for import", %{
    conn: conn,
    actor: actor
  } do
    config = Application.fetch_env!(:serviceradar_web_ng, :plugin_verification)
    Application.put_env(:serviceradar_web_ng, :plugin_verification, Keyword.put(config, :allow_unsigned_uploads, true))

    package = create_catalog_package!(actor, "v1.9.0", "live-first-party-plugin", "2.0.0")
    assert {:ok, replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)
    assert {:ok, _approved} = Packages.approve(replaced.id, %{}, actor: actor)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    refute has_element?(
             lv,
             "#plugin-catalog button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"
           )

    assert has_element?(lv, "#plugin-catalog tr", "kept (reviewed)")
  end

  test "a restore offered for a package approved after the page rendered changes nothing", %{
    conn: conn,
    actor: actor
  } do
    config = Application.fetch_env!(:serviceradar_web_ng, :plugin_verification)
    Application.put_env(:serviceradar_web_ng, :plugin_verification, Keyword.put(config, :allow_unsigned_uploads, true))

    package = create_catalog_package!(actor, "v2.0.0", "live-first-party-plugin", "2.0.0")
    assert {:ok, replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)

    import_button =
      "#plugin-catalog button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)
    assert has_element?(lv, import_button)

    assert {:ok, approved} = Packages.approve(replaced.id, %{}, actor: actor)
    assert approved.status == :approved

    html = lv |> element(import_button) |> render_click()

    assert html =~ "The package was approved or changed in the meantime; reload the page."
    current = Ash.get!(PluginPackage, package.id, actor: actor)
    assert current.status == :approved
    assert current.approved_at == approved.approved_at
    assert current.content_hash == Storage.sha256("replacement wasm payload")
    assert current.gpg_verified_at == nil
    assert current.gpg_key_id == nil
    assert current.verification_status == "replaced_by_upload"
    assert {:ok, {:binary, "replacement wasm payload"}} = Storage.fetch_blob(current.wasm_object_key)

    {:ok, reloaded_lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    refute render_async(reloaded_lv) =~ ~r/All \d+ imported/
  end

  test "approving from a review page whose package changed since it rendered approves nothing", %{
    conn: conn,
    actor: actor
  } do
    config = Application.fetch_env!(:serviceradar_web_ng, :plugin_verification)
    Application.put_env(:serviceradar_web_ng, :plugin_verification, Keyword.put(config, :allow_unsigned_uploads, true))

    assert {:ok, %{failed: []}} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.status == :staged

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert {:ok, _replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)

    selector = "form[phx-submit='approve_package']"
    html = lv |> form(selector, review: %{approved_capabilities: "get_config"}) |> render_submit()

    assert html =~ "The package changed since it was displayed; review it again"
    assert html =~ Storage.sha256("replacement wasm payload")
    assert Ash.get!(PluginPackage, package.id, actor: actor).status == :staged
    assert has_element?(lv, "input[name='review[approved_capabilities]'][value='get_config']")
    lv |> form(selector) |> render_submit()
    approved = Ash.get!(PluginPackage, package.id, actor: actor)
    assert approved.status == :approved
    assert approved.approved_capabilities == ["get_config"]
  end

  test "approving from a review page whose package bundle changed since it rendered approves nothing", %{
    conn: conn,
    actor: actor
  } do
    assert {:ok, %{failed: []}} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.status == :staged

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{package.id}")

    other_bundle = Storage.sha256("other bundle payload")

    package
    |> Ash.Changeset.for_update(:update, %{source_bundle_digest: other_bundle}, actor: actor)
    |> Ash.update!()

    html =
      lv
      |> form("form[phx-submit='approve_package']", review: %{approved_capabilities: "get_config"})
      |> render_submit()

    assert html =~ "The package changed since it was displayed; review it again"
    current = Ash.get!(PluginPackage, package.id, actor: actor)
    assert current.status == :staged
    assert current.approved_at == nil
    assert current.content_hash == package.content_hash
    assert current.source_bundle_digest == other_bundle
  end

  test "the Updates view lists staged packages first and filters by status", %{
    conn: conn,
    actor: actor
  } do
    staged =
      create_catalog_package!(actor, "v2.0.0", "live-updates-plugin-#{System.unique_integer([:positive])}", "2.0.0")

    approved =
      create_approved_package_version!(actor, "live-updates-approved-#{System.unique_integer([:positive])}", "1.0.0")

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/updates")

    assert has_element?(lv, "#imported-plugin-packages #imported-plugin-package-#{staged.id}")
    refute has_element?(lv, "#imported-plugin-packages #imported-plugin-package-#{approved.id}")

    lv
    |> form("#filter-imported-plugin-packages", %{"status" => "approved", "source_type" => ""})
    |> render_change()

    refute has_element?(lv, "#imported-plugin-packages #imported-plugin-package-#{staged.id}")
    assert has_element?(lv, "#imported-plugin-packages #imported-plugin-package-#{approved.id}")
  end

  test "first-party repository plugins are paginated ten at a time", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index_with_plugins(12))

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> element("button[phx-click='sync_first_party_catalog']")
    |> render_click()

    html = render_async(lv)

    assert html =~ "Showing 1-10 of 12"
    assert html =~ "Catalog Plugin 01"
    assert html =~ "Catalog Plugin 10"
    refute html =~ "Catalog Plugin 11"
    refute html =~ "Catalog Plugin 12"

    html =
      lv
      |> element("#first-party-catalog-next-page")
      |> render_click()

    assert html =~ "Showing 11-12 of 12"
    assert html =~ "Catalog Plugin 11"
    assert html =~ "Catalog Plugin 12"
    refute html =~ "Catalog Plugin 01"
  end

  test "catalog rows and the Updates package list paginate on their own pages", %{conn: conn, actor: actor} do
    unique = System.unique_integer([:positive])
    plugin_id = fn index -> "installed-plugin-#{unique}-#{String.pad_leading("#{index}", 2, "0")}" end

    # The Updates list shows every staged package in the instance, and the
    # shared fixture database can hold packages committed before this test
    # began. Count them the way the list does. It sorts newest first, so this
    # test's twelve packages always fill the first twelve rows and the page
    # boundaries below stay exact.
    # The list reads at most 100 packages.
    staged_total = min(length(Packages.list(%{"status" => "staged"}, actor: actor)) + 12, 100)

    for index <- 1..12 do
      create_catalog_package!(actor, "v9.0.0", plugin_id.(index), "1.0.#{index}")
    end

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ "Showing 1-10 of 12"
    assert html =~ "Live #{plugin_id.(1)}"
    assert html =~ "Live #{plugin_id.(10)}"
    refute html =~ "Live #{plugin_id.(11)}"
    refute html =~ "Live #{plugin_id.(12)}"

    lv
    |> element("#first-party-catalog-next-page")
    |> render_click()

    html = lv |> element("#plugin-catalog") |> render()

    assert html =~ "Showing 11-12 of 12"
    assert html =~ "Live #{plugin_id.(11)}"
    assert html =~ "Live #{plugin_id.(12)}"
    refute html =~ "Live #{plugin_id.(1)}"

    {:ok, updates, _html} = live(conn, ~p"/admin/plugins/updates")

    updates_html = updates |> element("#imported-plugin-packages") |> render()

    assert updates_html =~ "Showing 1-10 of #{staged_total}"
    for index <- 3..12, do: assert(updates_html =~ "Live #{plugin_id.(index)}")
    for index <- 1..2, do: refute(updates_html =~ "Live #{plugin_id.(index)}")

    updates
    |> element("#plugin-packages-next-page")
    |> render_click()

    updates_html = updates |> element("#imported-plugin-packages") |> render()

    assert updates_html =~ "Showing 11-#{min(staged_total, 20)} of #{staged_total}"
    for index <- 1..2, do: assert(updates_html =~ "Live #{plugin_id.(index)}")
    for index <- 3..12, do: refute(updates_html =~ "Live #{plugin_id.(index)}")
  end

  test "imports a first-party plugin from the catalog", %{conn: conn, actor: actor} do
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> element("button[phx-click='sync_first_party_catalog']")
    |> render_click()

    render_async(lv)

    lv
    |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']")
    |> render_click()

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.source_type == :first_party
    assert package.source_release_tag == "v2.0.0"
    assert package.source_bundle_digest == Storage.sha256(bundle())
    assert Storage.blob_exists?(package.wasm_object_key)
  end

  test "a release listing one plugin version twice offers its first entry once", %{conn: conn, actor: actor} do
    twin_digest = put_twin_release!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    assert has_element?(
             lv,
             "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"
           )

    assert lv
           |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-twin-plugin']")
           |> render()

    assert html =~
             "Not offered for import (1): live-twin-plugin 2.0.0 - the release index lists this plugin id and version more than once"

    assert html =~ "Import All (2)"

    lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()
    html = render_async(lv, 5_000)

    assert html =~ "2 imported, 0 skipped (already imported)."

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    assert html =~ "All 2 imported"
    refute has_element?(lv, "button[phx-click='import_first_party_plugin']")

    assert html =~
             "Not offered for import (1): live-twin-plugin 2.0.0 - the release index lists this plugin id and version more than once"

    assert [package] = Packages.list(%{"plugin_id" => "live-twin-plugin"}, actor: actor)
    assert package.source_bundle_digest == twin_digest
    refute package.source_bundle_digest == String.duplicate("b", 64)
  end

  test "a catalog row for a plugin version listed twice imports the entry it displays", %{conn: conn, actor: actor} do
    twin_digest = put_twin_release!()

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    lv
    |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-twin-plugin']")
    |> render_click()

    assert [package] = Packages.list(%{"plugin_id" => "live-twin-plugin"}, actor: actor)
    assert package.source_bundle_digest == twin_digest
    refute package.source_bundle_digest == String.duplicate("b", 64)
  end

  test "the catalog and the sync summary leave out the same entries of one release index", %{
    conn: conn,
    actor: actor
  } do
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index_with_left_out_entries())

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    assert lv
           |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']")
           |> render()

    refute has_element?(
             lv,
             "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-unversioned-plugin']"
           )

    assert html =~ "Showing 1 first-party plugin entry(s) from release v2.0.0."

    assert lv |> element("#plugin-catalog-left-out") |> render() =~
             "Not offered for import (2): live-first-party-plugin 2.0.0 - the release index lists this plugin id and version more than once; live-unversioned-plugin - the release index lists an entry without a version"

    system_actor = SystemActor.system(:first_party_plugin_sync)
    {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: system_actor)

    assert {:ok, summary} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    assert FirstPartySyncWorker.sync_summary(summary, "v2.0.0", repository)["left_out_entries"] ==
             [
               %{
                 "plugin_id" => "live-first-party-plugin",
                 "version" => "2.0.0",
                 "reason" => "the release index lists this plugin id and version more than once"
               },
               %{
                 "plugin_id" => "live-unversioned-plugin",
                 "version" => nil,
                 "reason" => "the release index lists an entry without a version"
               }
             ]
  end

  test "changing the selected release recomputes the left-out entries and the visible count", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, index_with_left_out_entries())
    [old_entry] = old_index()["plugins"]

    second_old_entry = %{
      old_entry
      | "plugin_id" => "old-second-plugin",
        "name" => "Old Second Plugin",
        "bundle_url" => "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/old-second-plugin.zip",
        "upload_signature_url" =>
          "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/old-second-plugin.upload-signature.json"
    }

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_old_index, %{
      "schema_version" => 1,
      "plugins" => [old_entry, second_old_entry]
    })

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    html = render_async(lv)

    assert html =~ "Showing 1 first-party plugin entry(s) from release v2.0.0."
    assert has_element?(lv, "#plugin-catalog-left-out")

    html =
      lv
      |> form("form[phx-change='select_first_party_release']", %{release_tag: "v1.0.0"})
      |> render_change()

    assert html =~ "Showing 2 first-party plugin entry(s) from release v1.0.0."
    refute has_element?(lv, "#plugin-catalog-left-out")

    html =
      lv
      |> form("form[phx-change='select_first_party_release']", %{release_tag: "v2.0.0"})
      |> render_change()

    assert html =~ "Showing 1 first-party plugin entry(s) from release v2.0.0."
    assert lv |> element("#plugin-catalog-left-out") |> render() =~ "Not offered for import (2):"
  end

  test "a row import of an entry the release index no longer offers imports nothing", %{conn: conn, actor: actor} do
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    [entry] = index()["plugins"]

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, %{
      "schema_version" => 1,
      "plugins" => [Map.delete(entry, "bundle_digest")]
    })

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_recorder, self())

    html =
      lv
      |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']")
      |> render_click()

    assert html =~ "First-party import failed"

    assert_received {:catalog_request,
                     "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/serviceradar-wasm-plugin-index.json"}

    refute_received {:catalog_request,
                     "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-first-party-plugin.zip"}

    assert [] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
  end

  test "an entry whose bundle has no signature address does not displace a usable duplicate", %{
    conn: conn,
    actor: actor
  } do
    [entry] = index()["plugins"]

    unsigned =
      entry
      |> Map.delete("upload_signature_url")
      |> Map.put(
        "bundle_url",
        "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-first-party-plugin-unsigned.zip"
      )

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, %{
      "schema_version" => 1,
      "plugins" => [unsigned, entry]
    })

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    assert lv |> element("#plugin-catalog-left-out") |> render() =~
             "Not offered for import (1): live-first-party-plugin 2.0.0 - the release index lists no complete artifact location"

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_recorder, self())

    lv
    |> element("button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']")
    |> render_click()

    assert_received {:catalog_request,
                     "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-first-party-plugin.zip"}

    refute_received {:catalog_request,
                     "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-first-party-plugin-unsigned.zip"}

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.source_bundle_digest == Storage.sha256(bundle())

    system_actor = SystemActor.system(:first_party_plugin_sync)
    {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: system_actor)

    assert {:ok, summary} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    assert FirstPartySyncWorker.sync_summary(summary, "v2.0.0", repository)["left_out_entries"] ==
             [
               %{
                 "plugin_id" => "live-first-party-plugin",
                 "version" => "2.0.0",
                 "reason" => "the release index lists no complete artifact location"
               }
             ]
  end

  test "a plugin version published by two releases is one catalog row and leaves neither release incomplete", %{
    conn: conn,
    actor: actor
  } do
    [entry] = index()["plugins"]

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_old_index, %{
      "schema_version" => 1,
      "plugins" => [
        %{
          entry
          | "bundle_url" =>
              "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/live-first-party-plugin.zip",
            "upload_signature_url" =>
              "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/live-first-party-plugin.upload-signature.json"
        }
      ]
    })

    stored = create_catalog_package!(actor, "v1.0.0", "live-first-party-plugin", "2.0.0")

    for patch <- 1..Packages.default_list_limit() do
      create_catalog_package!(actor, "v2.0.0", "live-window-filler", "0.0.#{patch}", @external_repo_url)
    end

    refute Enum.any?(Packages.list(%{}, actor: actor), &(&1.id == stored.id))
    import_button = "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")
    render_async(lv)

    select_release = fn release_tag ->
      lv
      |> form("form[phx-change='select_first_party_release']", %{release_tag: release_tag})
      |> render_change()

      lv |> element("#plugin-catalog table") |> render()
    end

    table = select_release.(FirstPartyReleaseClient.admin_all_releases_sentinel())

    assert [_one_row] = Regex.scan(~r/>live-first-party-plugin<\/div>/, table)
    assert table =~ "v1.0.0"
    refute table =~ "v2.0.0"
    assert has_element?(lv, ~s(#plugin-catalog table a[href="/admin/plugins/#{stored.id}"]), "View")
    refute has_element?(lv, import_button)
    refute has_element?(lv, "#plugin-catalog-left-out")
    assert lv |> element("button[phx-click='import_first_party_catalog'][disabled]") |> render() =~ "All 1 imported"
    assert render(lv) =~ "Showing 1 first-party plugin entry(s) from release v1.0.0."

    assert lv |> element("#plugin-catalog-repeats") |> render() =~
             "live-first-party-plugin 2.0.0 is also published in release v2.0.0"

    ids = Regex.scan(~r/ id="([^"]+)"/, render(lv), capture: :all_but_first)
    assert ids == Enum.uniq(ids)

    table = select_release.("v1.0.0")
    assert [_one_row] = Regex.scan(~r/>live-first-party-plugin<\/div>/, table)
    assert table =~ "v1.0.0"
    refute has_element?(lv, import_button)

    table = select_release.("v2.0.0")
    assert [_one_row] = Regex.scan(~r/>live-first-party-plugin<\/div>/, table)
    assert table =~ "v2.0.0"
    assert has_element?(lv, import_button)

    for release_tag <- ["v2.0.0", "v1.0.0"] do
      assert {:ok, %{left_out: [], complete_release: true}} =
               Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: release_tag, limit: 10)
    end

    assert {:ok, %{left_out: []}} = Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, limit: 10)
  end

  for action <- [:row_import, :import_all], change <- [:repo_url, :index_asset_name] do
    @changed_action action
    @changed_field change
    test "#{action} after the repository's #{change} changed imports nothing and reloads the catalog", %{
      conn: conn,
      actor: actor
    } do
      repository = create_live_test_key_repository!()
      {lv, import_button} = render_repository_catalog(conn, repository)

      new_value =
        case @changed_field do
          :repo_url -> @per_plugin_repo_url
          :index_asset_name -> "other-wasm-plugin-index.json"
        end

      repository
      |> Ash.Changeset.for_update(:update, %{@changed_field => new_value}, actor: system_actor())
      |> Ash.update!()

      Application.put_env(:serviceradar_web_ng, :plugin_live_test_request_recorder, self())

      html =
        case @changed_action do
          :row_import -> lv |> element(import_button) |> render_click()
          :import_all -> lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()
        end

      assert html =~
               "The repository changed since this catalog was loaded; the list was reloaded from its current settings."

      html = render_async(lv, 5_000)

      case @changed_field do
        :repo_url ->
          assert html =~ "(#{@per_plugin_repo_url})"
          assert has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='beta-sensor']")

        :index_asset_name ->
          assert html =~ "but none had other-wasm-plugin-index.json"
      end

      refute has_element?(lv, import_button)
      assert [] = requested_artifacts()
      assert [] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    end
  end

  for action <- [:row_import, :import_all, :unattended_sync] do
    @index_action action
    test "#{action} from a repository with a custom index asset records that asset on the package", %{
      conn: conn,
      actor: actor
    } do
      repository = create_live_test_key_repository!("custom-index.json")

      case @index_action do
        :row_import ->
          {lv, import_button} = render_repository_catalog(conn, repository)
          lv |> element(import_button) |> render_click()

        :import_all ->
          {lv, _import_button} = render_repository_catalog(conn, repository)
          lv |> element("button[phx-click='import_first_party_catalog']") |> render_click()
          render_async(lv, 5_000)

        :unattended_sync ->
          assert :ok =
                   FirstPartySyncWorker.perform(%Oban.Job{
                     args: %{"force" => true, "repo_url" => repository.repo_url, "release_tag" => "v2.0.0"}
                   })
      end

      assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
      assert package.source_repo_url == @external_repo_url
      assert package.source_metadata["import_index_asset_name"] == "custom-index.json"
    end
  end

  test "Import All reflects state, shows progress, and is idempotent", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> element("button[phx-click='sync_first_party_catalog']")
    |> render_click()

    # Importable work is visible before acting.
    assert render_async(lv) =~ "Import All (1)"

    # The click itself flips the button into an in-progress state while the
    # async import runs.
    html =
      lv
      |> element("button[phx-click='import_first_party_catalog']")
      |> render_click()

    assert html =~ "Importing"

    # Completion reports a summary and the action now reflects the imported
    # state (relabeled + disabled, nothing importable).
    html = render_async(lv, 5_000)
    assert html =~ "1 imported, 0 skipped"
    assert html =~ "All 1 imported"
    assert has_element?(lv, "button[phx-click='import_first_party_catalog'][disabled]")

    assert [package] =
             Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: system_actor())

    # Forcing the event again (bypassing the disabled button) is idempotent
    # server-side: the entry is skipped, nothing is re-imported or duplicated.
    render_click(lv, "import_first_party_catalog", %{})
    html = render_async(lv, 5_000)

    assert html =~ "0 imported, 1 skipped (already imported)"

    assert [%{id: same_id}] =
             Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: system_actor())

    assert same_id == package.id
  end

  test "Installed shows one row per plugin with its versions, behind-latest count and owner links", %{
    conn: conn,
    actor: actor
  } do
    unique = System.unique_integer([:positive])
    plugin_id = "live-installed-plugin-#{unique}"
    old = create_approved_package_version!(actor, plugin_id, "1.0.0")
    _latest = create_approved_package_version!(actor, plugin_id, "1.1.0")
    _staged = create_catalog_package!(actor, "v1.2.0", plugin_id, "1.2.0")
    rule_id = Ecto.UUID.generate()

    create_assignment!(actor, "agent-installed-manual-#{unique}", old.id)

    create_assignment!(actor, "agent-installed-rule-#{unique}", old.id,
      source: :policy,
      policy_id: "network-credential-rule:#{rule_id}:inventory"
    )

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins")

    row = "#installed-plugin-#{Components.dom_id_segment(plugin_id)}"
    assert find_installed_row(lv, row) == :found

    assert has_element?(lv, row, "1.1.0")
    assert has_element?(lv, "#{row}-awaiting-review", "1.2.0 awaiting review")
    assert has_element?(lv, "#{row}-behind", "2 behind latest")
    assert has_element?(lv, "#{row} a[href='/settings/networks/credentials/#{rule_id}/edit']")

    # Three versions, one row: versions are history on the package page.
    rows =
      lv
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#installed-plugins-rows tr")
      |> Enum.count(&(LazyHTML.text(&1) =~ plugin_id))

    assert rows == 1
  end

  test "plugin views are tabs that link to each other under the prefix they were opened with", %{conn: conn} do
    {:ok, installed, _html} = live(conn, ~p"/settings/agents/plugins")

    assert has_element?(installed, "#plugins-tab-installed[aria-current='page']")
    assert has_element?(installed, "#installed-plugins")

    {:ok, updates, _html} =
      installed
      |> element("#plugins-tab-updates")
      |> render_click()
      |> follow_redirect(conn, ~p"/settings/agents/plugins/updates")

    assert has_element?(updates, "#plugins-tab-updates[aria-current='page']")
    assert has_element?(updates, "#imported-plugin-packages")

    {:ok, catalog, _html} =
      updates
      |> element("#plugins-tab-catalog")
      |> render_click()
      |> follow_redirect(conn, ~p"/settings/agents/plugins/catalog")

    assert has_element?(catalog, "#plugins-tab-catalog[aria-current='page']")
    assert has_element?(catalog, "#plugin-catalog")

    {:ok, staging, _html} =
      catalog
      |> element("#plugins-new-package")
      |> render_click()
      |> follow_redirect(conn, ~p"/settings/agents/plugins/new")

    assert has_element?(staging, "form[phx-submit='create_package']")

    {:ok, legacy, _html} = live(conn, ~p"/admin/plugins")
    assert has_element?(legacy, "#plugins-tab-catalog[href='/admin/plugins/catalog']")
  end

  for {view, path} <- [
        {InstalledLive, "/settings/agents/plugins"},
        {UpdatesLive, "/settings/agents/plugins/updates"},
        {CatalogLive, "/settings/agents/plugins/catalog"},
        {ShowLive, "/settings/agents/plugins/:id"}
      ] do
    @view view
    @path path

    test "#{inspect(view)} disconnected mount and render make no database queries", %{user: user} do
      view = @view
      id = Ecto.UUID.generate()
      params = if view == ShowLive, do: %{"id" => id}, else: %{}
      url = "http://localhost" <> String.replace(@path, ":id", id)

      # The socket the LiveView runtime provides before connecting: a resolved
      # Scope with precomputed permissions, a flash and a lifecycle for streams.
      socket = %Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          live_action: if(view == ShowLive, do: :show, else: :index),
          current_scope: Scope.for_user(user, permissions: RBACCatalog.permissions_for_role(:admin))
        },
        private: %{live_temp: %{}, lifecycle: %Lifecycle{}},
        router: ServiceRadarWebNGWeb.Router,
        view: view,
        endpoint: ServiceRadarWebNGWeb.Endpoint
      }

      test_pid = self()
      handler_id = "plugins-repo-query-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:service_radar, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          # Handlers run in the querying process; count only this test's
          # direct mount/handle_params/render calls, not other processes'.
          if self() == test_pid, do: send(test_pid, {:repo_query, metadata.query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:ok, socket} = view.mount(params, %{}, socket)
      assert {:noreply, socket} = view.handle_params(params, url, socket)
      {:cont, socket} = ShellHook.on_mount(:default, %{}, %{}, socket)
      _html = render_component(&view.render/1, socket.assigns)

      refute_received {:repo_query, _}
    end
  end

  test "plugin assignment agent selector excludes stale agents", %{conn: conn, actor: actor} do
    gateway = gateway_fixture(%{id: "plugin-agent-gw", component_id: "plugin-agent-component"})
    agent_fixture(gateway, %{uid: "agent-active-plugin", name: "Agent Active Plugin"})

    stale_agent = agent_fixture(gateway, %{uid: "agent-stale-plugin", name: "Agent Stale Plugin"})

    stale_agent
    |> Ash.Changeset.for_update(:update, %{}, actor: system_actor())
    |> Ash.Changeset.force_change_attribute(:status, :unavailable)
    |> Ash.Changeset.force_change_attribute(
      :last_seen_time,
      DateTime.shift(DateTime.utc_now(), hour: -1)
    )
    |> Ash.update!()

    assert {:ok, %{failed: []}} =
             Packages.sync_first_party_plugins(
               actor: actor,
               repo_url: @repo_url,
               release_tag: "v2.0.0",
               limit: 10
             )

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)

    {:ok, _lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ "Agent Active Plugin"
    assert html =~ "agent-active-plugin"
    refute html =~ "Agent Stale Plugin"
    refute html =~ "agent-stale-plugin"
  end

  test "shows an authenticated partition preview without exposing a partition field", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{id: "plugin-preview-gw", component_id: "plugin-preview-component"})

    agent = agent_fixture(gateway, %{uid: "agent-preview-plugin", name: "Agent Preview Plugin"})
    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package = create_approved_package_version!(actor, "live-preview-plugin", "1.0.0")
    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ "Assign to Agent"
    refute html =~ "assignment[partition_id]"
    refute html =~ "name=\"partition_id\""

    html =
      lv
      |> form("form[phx-submit='create_assignment']", %{
        "assignment" => %{"agent_uid" => agent.uid}
      })
      |> render_change()

    assert html =~ "Authenticated partition: #{partition_id}"
    assert html =~ "current live mTLS control session"
    refute html =~ "assignment[partition_id]"
    refute html =~ "name=\"partition_id\""
  end

  test "does not enable assign until the selected agent has a live control session", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-offline-preview-gw",
        component_id: "plugin-offline-preview-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-offline-preview-plugin",
        name: "Agent Offline Preview Plugin"
      })

    package = create_approved_package_version!(actor, "live-offline-preview-plugin", "1.0.0")
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{package.id}")

    html =
      lv
      |> form("form[phx-submit='create_assignment']", %{
        "assignment" => %{"agent_uid" => agent.uid}
      })
      |> render_change()

    assert html =~ "Authenticated partition: unavailable"
    assert html =~ "The live control session did not provide a trustworthy partition."
    assert html =~ ~s(disabled)
  end

  test "hides quarantined manual history from the normal assignment workflow", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-manual-gw",
        component_id: "plugin-legacy-manual-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-manual-plugin",
        name: "Agent Legacy Manual Plugin"
      })

    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package = create_approved_package_version!(actor, "live-legacy-manual-plugin", "1.0.0")
    assignment = create_assignment!(actor, agent.uid, package.id)
    quarantine_assignment!(assignment.id)

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    refute html =~ "Unbound legacy manual assignment"
    refute html =~ "Legacy recovery candidates"
    refute has_element?(lv, "#assignment-#{assignment.id}")
    refute has_element?(lv, "#request-manual-reapproval-#{assignment.id}")
    assert legacy_unbound_row?(assignment.id)
  end

  test "keeps incompatible quarantined history hidden and disabled", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-schema-gw",
        component_id: "plugin-legacy-schema-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-schema-plugin",
        name: "Agent Legacy Schema Plugin"
      })

    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package = create_approved_package_version!(actor, "live-legacy-schema-plugin", "1.0.0")
    assignment = create_assignment!(actor, agent.uid, package.id)
    quarantine_assignment!(assignment.id)

    current_schema = %{
      "type" => "object",
      "additionalProperties" => true,
      "required" => ["now_required"],
      "properties" => %{"now_required" => %{"type" => "string"}}
    }

    package
    |> Ash.Changeset.for_update(:update, %{config_schema: current_schema}, actor: actor)
    |> Ash.update!(actor: actor)

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    refute html =~ "Inactive legacy record"
    refute html =~ "Its old configuration cannot be migrated safely."
    refute has_element?(lv, "#request-manual-reapproval-#{assignment.id}")
    refute has_element?(lv, "#assignment-#{assignment.id}")
    refute html =~ "Legacy recovery candidates"
    assert legacy_unbound_row?(assignment.id)
  end

  test "allows a fresh assignment without mutating quarantined history", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-upsert-gw",
        component_id: "plugin-legacy-upsert-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-upsert-plugin",
        name: "Agent Legacy Upsert Plugin"
      })

    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package = create_approved_package_version!(actor, "live-legacy-upsert-plugin", "1.0.0")
    assignment = create_assignment!(actor, agent.uid, package.id)
    quarantine_assignment!(assignment.id)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{package.id}")

    html =
      lv
      |> form("form[phx-submit='create_assignment']", %{
        "assignment" => %{
          "agent_uid" => agent.uid,
          "interval_seconds" => "60",
          "timeout_seconds" => "10",
          "params" => "{}",
          "permissions_override" => "{}",
          "resources_override" => "{}"
        }
      })
      |> render_submit()

    assert html =~ "Assignment created"
    refute html =~ "Use its recovery action instead of updating it."
    assert legacy_unbound_row?(assignment.id)

    current =
      %{"agent_uid" => agent.uid, "plugin_package_id" => package.id}
      |> Assignments.list()
      |> Enum.find(fn candidate -> candidate.id != assignment.id end)

    assert current.enabled
    assert current.partition_id == partition_id
  end

  test "keeps offline quarantined history out of the operator workflow", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-offline-gw",
        component_id: "plugin-legacy-offline-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-offline-plugin",
        name: "Agent Legacy Offline Plugin"
      })

    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    package = create_approved_package_version!(actor, "live-legacy-offline-plugin", "1.0.0")
    assignment = create_assignment!(actor, agent.uid, package.id)
    quarantine_assignment!(assignment.id)
    unregister_control_session!(partition_id, agent.uid)

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    refute html =~ "Legacy record waiting for agent connection"
    refute has_element?(lv, "#request-manual-reapproval-#{assignment.id}")
    refute has_element?(lv, "#assignment-#{assignment.id}")
    refute html =~ "Legacy recovery candidates"
    assert legacy_unbound_row?(assignment.id)
  end

  test "hides policy history while authoritative reconcilers restore desired state", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-policy-gw",
        component_id: "plugin-legacy-policy-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-policy-plugin",
        name: "Agent Legacy Policy Plugin"
      })

    partition_id = "tonka01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package = create_approved_package_version!(actor, "live-legacy-policy-plugin", "1.0.0")
    policy = create_plugin_target_policy!(actor, package.id)

    assignment =
      create_assignment!(actor, agent.uid, package.id, source: :policy, policy_id: policy.id)

    quarantine_assignment!(assignment.id)

    user = grant_permissions(admin_user_fixture(), ["plugins.view", "settings.plugins.manage"])

    {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/admin/plugins/#{package.id}")
    html = render(lv)

    refute html =~ "Unbound legacy policy assignment"
    refute html =~ "Legacy recovery candidates"
    refute has_element?(lv, "#assignment-#{assignment.id}")
    refute has_element?(lv, "#request-policy-reconciliation-#{assignment.id}")
    assert legacy_unbound_row?(assignment.id)
  end

  test "keeps unsupported historical policy owners hidden and auditable", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-unsupported-policy-gw",
        component_id: "plugin-legacy-unsupported-policy-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-unsupported-policy-plugin",
        name: "Agent Legacy Unsupported Policy Plugin"
      })

    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package =
      create_approved_package_version!(actor, "live-legacy-unsupported-policy-plugin", "1.0.0")

    assignment =
      create_assignment!(actor, agent.uid, package.id,
        source: :policy,
        policy_id: "ansible:awx-inventory-sync"
      )

    quarantine_assignment!(assignment.id)

    user = grant_permissions(admin_user_fixture(), ["plugins.view", "settings.plugins.manage"])

    {:ok, lv, html} = live(log_in_user(conn, user), ~p"/admin/plugins/#{package.id}")

    refute html =~ "Unbound legacy policy assignment"
    refute html =~ "ansible:awx-inventory-sync"
    refute html =~ "Legacy recovery candidates"
    refute has_element?(lv, "#assignment-#{assignment.id}")
    refute has_element?(lv, "#request-policy-reconciliation-#{assignment.id}")
    assert legacy_unbound_row?(assignment.id)
  end

  test "does not expose credential-rule history as an operator recovery action",
       %{
         conn: conn,
         actor: actor
       } do
    gateway =
      gateway_fixture(%{
        id: "plugin-legacy-credential-gw",
        component_id: "plugin-legacy-credential-component"
      })

    agent =
      agent_fixture(gateway, %{
        uid: "agent-legacy-credential-plugin",
        name: "Agent Legacy Credential Plugin"
      })

    partition_id = "farm01"
    register_control_session!(agent.uid, partition_id)

    on_exit(fn ->
      ProcessRegistry.unregister({:agent_control, partition_id, agent.uid, node()})
    end)

    package = create_approved_package_version!(actor, "live-legacy-credential-plugin", "1.0.0")

    assignment =
      create_assignment!(actor, agent.uid, package.id,
        source: :policy,
        policy_id: "network-credential-rule:#{Ash.UUID.generate()}:inventory_enrichment"
      )

    quarantine_assignment!(assignment.id)

    user = grant_permissions(admin_user_fixture(), ["plugins.view", "settings.plugins.manage"])

    {:ok, lv, html} = live(log_in_user(conn, user), ~p"/admin/plugins/#{package.id}")

    refute html =~ "Credential permission required"
    refute html =~ "Legacy recovery candidates"
    refute has_element?(lv, "#assignment-#{assignment.id}")
    refute has_element?(lv, "#request-policy-reconciliation-#{assignment.id}")
    assert legacy_unbound_row?(assignment.id)
  end

  test "lists assignments whose owner is gone and retracts them for plugin managers", %{
    conn: conn,
    actor: actor
  } do
    package = create_approved_package_version!(actor, "live-orphaned-owner-plugin", "1.0.0")

    orphan =
      create_assignment!(actor, "agent-orphaned-owner-#{System.unique_integer([:positive])}", package.id,
        source: :policy,
        policy_id: Ecto.UUID.generate()
      )

    user = grant_permissions(admin_user_fixture(), ["plugins.view", "settings.plugins.manage"])

    {:ok, lv, _html} = live(log_in_user(conn, user), ~p"/admin/plugins")

    assert has_element?(lv, "#orphaned-plugin-assignments")
    assert has_element?(lv, "#orphaned-assignment-#{orphan.id}", "Deleted")

    html =
      lv
      |> element("#retract-orphaned-assignment-#{orphan.id}")
      |> render_click()

    assert html =~ "Retracted 1 orphaned assignment(s)"
    refute has_element?(lv, "#orphaned-assignment-#{orphan.id}")

    assert {:ok, retracted} = Assignments.get(orphan.id, actor: system_actor())
    assert retracted.enabled == false
    assert retracted.disabled_reason == :orphaned_owner_cleanup
    assert retracted.disabled_by == to_string(user.id)
  end

  test "hides the orphaned-assignment report and refuses retraction without plugin management", %{
    conn: conn,
    actor: actor
  } do
    package = create_approved_package_version!(actor, "live-orphaned-owner-viewer-plugin", "1.0.0")

    orphan =
      create_assignment!(actor, "agent-orphaned-viewer-#{System.unique_integer([:positive])}", package.id,
        source: :policy,
        policy_id: Ecto.UUID.generate()
      )

    viewer = grant_permissions(admin_user_fixture(), ["plugins.view"])

    {:ok, lv, _html} = live(log_in_user(conn, viewer), ~p"/admin/plugins")

    refute has_element?(lv, "#orphaned-plugin-assignments")
    assert render_click(lv, "retract_all_orphaned_assignments", %{}) =~ "permission"

    assert {:ok, %{enabled: true}} = Assignments.get(orphan.id, actor: system_actor())
  end

  test "removes an assignment without crashing when delete returns success", %{
    conn: conn,
    actor: actor
  } do
    gateway = gateway_fixture(%{id: "plugin-delete-gw", component_id: "plugin-delete-component"})
    agent = agent_fixture(gateway, %{uid: "agent-delete-plugin", name: "Agent Delete Plugin"})
    package = create_approved_package_version!(actor, "live-delete-plugin", "1.0.0")
    assignment = create_assignment!(actor, agent.uid, package.id)

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ "Agent Delete Plugin"

    html =
      lv
      |> element("button[phx-click='delete_assignment'][phx-value-id='#{assignment.id}']")
      |> render_click()

    assert html =~ "Assignment removed"
    assert {:error, :not_found} = Assignments.get(assignment.id)
  end

  test "shows and runs latest-version assignment upgrade", %{conn: conn, actor: actor} do
    gateway =
      gateway_fixture(%{id: "plugin-upgrade-gw", component_id: "plugin-upgrade-component"})

    agent = agent_fixture(gateway, %{uid: "agent-upgrade-plugin", name: "Agent Upgrade Plugin"})
    plugin_id = "live-upgrade-plugin-#{System.unique_integer([:positive])}"
    old_package = create_approved_package_version!(actor, plugin_id, "1.0.0")
    new_package = create_approved_package_version!(actor, plugin_id, "1.1.0")
    assignment = create_assignment!(actor, agent.uid, old_package.id)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{new_package.id}")

    assert has_element?(
             lv,
             "#assignment-version-#{assignment.id}",
             "version 1.0.0 -> newer 1.1.0"
           )

    assert has_element?(
             lv,
             "#upgrade-assignment-#{assignment.id}[phx-value-target-package-id='#{new_package.id}']"
           )

    html =
      lv
      |> element("#upgrade-assignment-#{assignment.id}")
      |> render_click()

    assert html =~ "Assignment upgraded"
    assert upgraded_assignment!(actor, assignment.id).plugin_package_id == new_package.id
  end

  test "does not present an older approved version as the latest upgrade", %{
    conn: conn,
    actor: actor
  } do
    gateway =
      gateway_fixture(%{id: "plugin-current-gw", component_id: "plugin-current-component"})

    agent = agent_fixture(gateway, %{uid: "agent-current-plugin", name: "Agent Current Plugin"})
    plugin_id = "live-current-plugin-#{System.unique_integer([:positive])}"
    old_package = create_approved_package_version!(actor, plugin_id, "1.0.0")
    current_package = create_approved_package_version!(actor, plugin_id, "1.1.0")
    assignment = create_assignment!(actor, agent.uid, current_package.id)

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{current_package.id}")

    assert has_element?(
             lv,
             "#assignment-version-#{assignment.id}",
             "version 1.1.0 · latest approved"
           )

    refute has_element?(lv, "#upgrade-assignment-#{assignment.id}")

    assert has_element?(
             lv,
             "#assignment-version-select-#{assignment.id} option[value='#{old_package.id}']",
             "1.0.0 (rollback)"
           )

    assert has_element?(
             lv,
             "#assignment-version-select-#{assignment.id} option[value='']",
             "Change version"
           )
  end

  test "upgrades an assignment to a selected approved version", %{conn: conn, actor: actor} do
    gateway =
      gateway_fixture(%{id: "plugin-version-gw", component_id: "plugin-version-component"})

    agent = agent_fixture(gateway, %{uid: "agent-version-plugin", name: "Agent Version Plugin"})
    plugin_id = "live-version-plugin-#{System.unique_integer([:positive])}"
    old_package = create_approved_package_version!(actor, plugin_id, "1.0.0")
    middle_package = create_approved_package_version!(actor, plugin_id, "1.1.0")
    latest_package = create_approved_package_version!(actor, plugin_id, "1.2.0")
    assignment = create_assignment!(actor, agent.uid, old_package.id)

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{latest_package.id}")

    assert html =~ "1.1.0"
    assert html =~ "1.2.0"

    html =
      lv
      |> form("form[phx-submit='upgrade_assignment'][phx-value-id='#{assignment.id}']", %{
        "assignment_upgrade" => %{"target_package_id" => middle_package.id}
      })
      |> render_submit()

    assert html =~ "Assignment upgraded"
    assert upgraded_assignment!(actor, assignment.id).plugin_package_id == middle_package.id
  end

  test "policy-owned assignments show policy messaging instead of upgrade controls", %{
    conn: conn,
    actor: actor
  } do
    gateway = gateway_fixture(%{id: "plugin-policy-gw", component_id: "plugin-policy-component"})
    agent = agent_fixture(gateway, %{uid: "agent-policy-plugin", name: "Agent Policy Plugin"})
    plugin_id = "live-policy-plugin-#{System.unique_integer([:positive])}"
    old_package = create_approved_package_version!(actor, plugin_id, "1.0.0")
    new_package = create_approved_package_version!(actor, plugin_id, "1.1.0")
    create_assignment!(actor, agent.uid, old_package.id, source: :policy)

    {:ok, _lv, html} = live(conn, ~p"/admin/plugins/#{new_package.id}")

    assert html =~ "managed by policy"
    refute html =~ "phx-value-target-package-id=\"#{new_package.id}\""
  end

  test "stale duplicate-create failures show upgrade guidance", %{conn: conn, actor: actor} do
    gateway =
      gateway_fixture(%{id: "plugin-duplicate-gw", component_id: "plugin-duplicate-component"})

    agent =
      agent_fixture(gateway, %{uid: "agent-duplicate-plugin", name: "Agent Duplicate Plugin"})

    package = create_approved_package_version!(actor, "live-duplicate-plugin", "1.0.0")

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/#{package.id}")

    _assignment = create_assignment!(actor, agent.uid, package.id)

    html =
      lv
      |> form("form[phx-submit='create_assignment']", %{
        "assignment" => %{
          "agent_uid" => agent.uid,
          "interval_seconds" => "60",
          "timeout_seconds" => "10",
          "params" => "{}",
          "permissions_override" => "{}",
          "resources_override" => "{}"
        }
      })
      |> render_submit()

    assert html =~ "already has this plugin enabled"
    assert html =~ "upgrade or version selector"
  end

  test "does not offer manual assignment for producer-schedule plugins", %{
    conn: conn,
    actor: actor
  } do
    package =
      create_approved_package_version!(actor, "live-schedule-defaults-plugin", "1.0.0",
        producer_schedules: [
          %{
            "schedule_id" => "opentext-nom.inventory.refresh",
            "default_cadence_seconds" => 86_400,
            "min_cadence_seconds" => 3_600,
            "max_cadence_seconds" => 2_592_000,
            "timeout_seconds" => 900
          }
        ]
      )

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ "Do not assign this plugin here"
    assert html =~ "Settings → Networks → Credentials"
    refute html =~ ~s(name="assignment[interval_seconds]")
    refute has_element?(lv, "form[phx-submit='create_assignment']")

    html =
      render_click(lv, "create_assignment", %{
        "assignment" => %{
          "agent_uid" => "agent-ignored",
          "interval_seconds" => "86400",
          "timeout_seconds" => "900"
        }
      })

    assert html =~ "assigned from a credential rule"
  end

  test "shows first-party package provenance", %{conn: conn, actor: actor} do
    assert {:ok, %{failed: []}} =
             Packages.sync_first_party_plugins(
               actor: actor,
               repo_url: @repo_url,
               release_tag: "v2.0.0",
               limit: 10
             )

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)

    {:ok, _lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ "First-party Provenance"
    assert html =~ "v2.0.0"

    assert html =~
             "registry.carverauto.dev/serviceradar/wasm-plugin-live-first-party-plugin:v2.0.0"
  end

  test "without a signing secret an upload still shows the package as stored", %{conn: conn, actor: actor} do
    assert {:ok, %{failed: []}} =
             Packages.sync_first_party_plugins(actor: actor, repo_url: @repo_url, release_tag: "v2.0.0", limit: 10)

    assert [package] = Packages.list(%{"plugin_id" => "live-first-party-plugin"}, actor: actor)
    assert package.status == :staged
    remove_signing_secret()
    verified_at_id = "admin-plugin-package-#{package.id}-gpg-verified-at"

    {:ok, lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ verified_at_id
    refute html =~ "x-serviceradar-plugin-token"

    upload =
      file_input(lv, "form[phx-submit='upload_wasm']", :wasm_blob, [
        %{name: "replacement.wasm", content: "replacement wasm payload", type: "application/wasm"}
      ])

    render_upload(upload, "replacement.wasm")
    html = lv |> form("form[phx-submit='upload_wasm']") |> render_submit()

    assert html =~ "Wasm blob uploaded"
    refute html =~ verified_at_id
    assert html =~ "Not verified"
    assert html =~ ~r/Blob stored<\/div>\s*<div class="text-xs">Stored/
  end

  test "without a signing secret an approved package with a stored blob shows no upload warning", %{
    conn: conn,
    actor: actor
  } do
    package = create_approved_package_version!(actor, "live-no-secret-plugin", "1.0.0")
    assert :ok = Storage.put_blob(Storage.object_key_for(package), "stored wasm payload")
    remove_signing_secret()

    {:ok, _lv, html} = live(conn, ~p"/admin/plugins/#{package.id}")

    assert html =~ ~r/Blob stored<\/div>\s*<div class="text-xs">Stored/
    refute html =~ "Upload the Wasm blob before assigning this package."
    refute html =~ "x-serviceradar-plugin-token"
  end

  def release do
    %{
      "tag_name" => "v2.0.0",
      "name" => "ServiceRadar v2.0.0",
      "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v2.0.0",
      "assets" => [
        %{
          "name" => "serviceradar-wasm-plugin-index.json",
          "browser_download_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/serviceradar-wasm-plugin-index.json"
        }
      ]
    }
  end

  def old_release do
    %{
      "tag_name" => "v1.0.0",
      "name" => "ServiceRadar v1.0.0",
      "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v1.0.0",
      "assets" => [
        %{
          "name" => "serviceradar-wasm-plugin-index.json",
          "browser_download_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/serviceradar-wasm-plugin-index.json"
        }
      ]
    }
  end

  def external_release do
    %{
      "tag_name" => "v2.0.0",
      "name" => "Example inventory plugin v2.0.0",
      "html_url" => "https://github.com/carverauto/serviceradar-plugin-example-inventory/releases/tag/v2.0.0",
      "assets" => [
        %{
          "name" => "serviceradar-wasm-plugin-index.json",
          "browser_download_url" =>
            "https://github.com/carverauto/serviceradar-plugin-example-inventory/releases/download/v2.0.0/serviceradar-wasm-plugin-index.json"
        },
        %{
          "name" => "custom-index.json",
          "browser_download_url" =>
            "https://github.com/carverauto/serviceradar-plugin-example-inventory/releases/download/v2.0.0/custom-index.json"
        }
      ]
    }
  end

  def index do
    %{
      "schema_version" => 1,
      "plugins" => [
        %{
          "plugin_id" => "live-first-party-plugin",
          "name" => "Live First-party Plugin",
          "version" => "2.0.0",
          "bundle_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-first-party-plugin.zip",
          "upload_signature_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-first-party-plugin.upload-signature.json",
          "bundle_digest" => Storage.sha256(bundle()),
          "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-live-first-party-plugin:v2.0.0"
        }
      ]
    }
  end

  def old_index do
    %{
      "schema_version" => 1,
      "plugins" => [
        %{
          "plugin_id" => "old-first-party-plugin",
          "name" => "Old First-party Plugin",
          "version" => "1.0.0",
          "bundle_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/old-first-party-plugin.zip",
          "upload_signature_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/v1.0.0/old-first-party-plugin.upload-signature.json",
          "bundle_digest" => Storage.sha256(bundle()),
          "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-old-first-party-plugin:v1.0.0"
        }
      ]
    }
  end

  # A repository that publishes one release per plugin, which is the documented
  # third-party pattern: the tag names the plugin, so it never matches the
  # first-party `vX.Y.Z` shape.
  def per_plugin_releases do
    [
      per_plugin_release("alpha-sensor", "0.1.0"),
      per_plugin_release("beta-sensor", "0.2.0")
    ]
  end

  def per_plugin_release(plugin_id, version) do
    tag = "#{plugin_id}-v#{version}"

    %{
      "tag_name" => tag,
      "name" => "#{plugin_id} #{version}",
      "html_url" => "https://github.com/carverauto/serviceradar-plugin-per-plugin-tags/releases/tag/#{tag}",
      "assets" => [
        %{
          "name" => "serviceradar-wasm-plugin-index.json",
          "browser_download_url" =>
            "https://github.com/carverauto/serviceradar-plugin-per-plugin-tags/releases/download/#{tag}/serviceradar-wasm-plugin-index.json"
        }
      ]
    }
  end

  def per_plugin_index(plugin_id, name, version) do
    tag = "#{plugin_id}-v#{version}"

    %{
      "schema_version" => 1,
      "release_tag" => tag,
      "plugins" => [
        %{
          "plugin_id" => plugin_id,
          "name" => name,
          "version" => version,
          "bundle_url" =>
            "https://github.com/carverauto/serviceradar-plugin-per-plugin-tags/releases/download/#{tag}/#{plugin_id}.zip",
          "upload_signature_url" =>
            "https://github.com/carverauto/serviceradar-plugin-per-plugin-tags/releases/download/#{tag}/#{plugin_id}.upload-signature.json",
          "bundle_digest" => Storage.sha256(bundle())
        }
      ]
    }
  end

  def external_index do
    %{
      "schema_version" => 1,
      "plugins" => [
        %{
          "plugin_id" => "live-first-party-plugin",
          "name" => "Live First-party Plugin",
          "version" => "2.0.0",
          "bundle_url" =>
            "https://github.com/carverauto/serviceradar-plugin-example-inventory/releases/download/v2.0.0/live-first-party-plugin.zip",
          "upload_signature_url" =>
            "https://github.com/carverauto/serviceradar-plugin-example-inventory/releases/download/v2.0.0/live-first-party-plugin.upload-signature.json",
          "bundle_digest" => Storage.sha256(bundle()),
          "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-live-first-party-plugin:v2.0.0"
        }
      ]
    }
  end

  def index_with_replaced_entry(include_pending?) do
    replaced_entry = %{
      "plugin_id" => "live-replaced-plugin",
      "name" => "Live Replaced Plugin",
      "version" => "1.0.0",
      "bundle_url" => "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-replaced-plugin.zip",
      "upload_signature_url" =>
        "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-replaced-plugin.upload-signature.json",
      "bundle_digest" => Storage.sha256("live replaced plugin bundle"),
      "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-live-replaced-plugin:v2.0.0"
    }

    pending = if include_pending?, do: index()["plugins"], else: []
    %{"schema_version" => 1, "plugins" => pending ++ [replaced_entry]}
  end

  def index_with_plugins(count) do
    %{
      "schema_version" => 1,
      "plugins" =>
        Enum.map(1..count, fn index ->
          suffix = index |> Integer.to_string() |> String.pad_leading(2, "0")

          %{
            "plugin_id" => "catalog-plugin-#{suffix}",
            "name" => "Catalog Plugin #{suffix}",
            "version" => "2.0.#{index}",
            "bundle_url" =>
              "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/catalog-plugin-#{suffix}.zip",
            "upload_signature_url" =>
              "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/catalog-plugin-#{suffix}.upload-signature.json",
            "bundle_digest" => Storage.sha256("catalog plugin #{suffix}"),
            "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-catalog-#{suffix}:v2.0.#{index}"
          }
        end)
    }
  end

  def bundle do
    case Application.get_env(:serviceradar_web_ng, :plugin_live_test_bundle) ||
           Process.get(:live_first_party_bundle) do
      nil ->
        path =
          Path.join(
            System.tmp_dir!(),
            "live-first-party-plugin-#{System.unique_integer([:positive])}.zip"
          )

        try do
          {:ok, _zip} =
            :zip.create(String.to_charlist(path), [
              {~c"plugin.yaml", @manifest_yaml},
              {~c"plugin.wasm", @wasm}
            ])

          payload = File.read!(path)
          Process.put(:live_first_party_bundle, payload)
          payload
        after
          File.rm(path)
        end

      payload ->
        payload
    end
  end

  def upload_signature do
    case Application.get_env(:serviceradar_web_ng, :plugin_live_test_signature) ||
           Process.get(:live_first_party_signature) do
      nil ->
        signature =
          @manifest
          |> UploadSignature.verification_payload(Storage.sha256(@wasm))
          |> then(
            &:crypto.sign(:eddsa, :none, &1, [
              Process.get(:live_first_party_private_key),
              :ed25519
            ])
          )
          |> Base.encode64()

        payload = %{
          "algorithm" => "ed25519",
          "key_id" => "live-test",
          "signature" => signature
        }

        Process.put(:live_first_party_signature, payload)
        payload

      payload ->
        payload
    end
  end

  defp index_with_left_out_entries do
    [entry] = index()["plugins"]

    unversioned =
      entry
      |> Map.delete("version")
      |> Map.merge(%{
        "plugin_id" => "live-unversioned-plugin",
        "name" => "Live Unversioned Plugin",
        "bundle_url" => "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-unversioned-plugin.zip",
        "upload_signature_url" =>
          "https://github.com/carverauto/serviceradar/releases/download/v2.0.0/live-unversioned-plugin.upload-signature.json"
      })

    %{"schema_version" => 1, "plugins" => [entry, entry, unversioned]}
  end

  defp assert_catalog_cleared_for_new_source(lv, import_button) do
    html = render(lv)
    assert html =~ "(#{@per_plugin_repo_url})"
    refute html =~ "(#{@external_repo_url})"
    refute html =~ "first-party plugin entry(s)"
    refute has_element?(lv, import_button)
    refute has_element?(lv, "#select-plugin-release-form option[value='v2.0.0']")
    refute has_element?(lv, "button[phx-click='import_first_party_catalog']:not([disabled])")

    render_change(lv, "select_first_party_release", %{"release_tag" => "v2.0.0"})
    refute has_element?(lv, "#select-plugin-release-form option[value='v2.0.0']")
    refute has_element?(lv, import_button)
  end

  defp unread_catalog_requests(found \\ []) do
    receive do
      {:catalog_request, url} -> unread_catalog_requests([url | found])
    after
      0 -> found
    end
  end

  defp requested_artifacts(found \\ []) do
    receive do
      {:catalog_request, url} ->
        if String.ends_with?(url, ".zip") or String.ends_with?(url, ".upload-signature.json"),
          do: requested_artifacts([url | found]),
          else: requested_artifacts(found)
    after
      0 -> found
    end
  end

  defp put_twin_release! do
    twin_digest = put_twin_bundle!()

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_index, %{
      "schema_version" => 1,
      "plugins" =>
        index()["plugins"] ++ [twin_entry("v2.0.0", twin_digest), twin_entry("v2.0.0", String.duplicate("b", 64))]
    })

    twin_digest
  end

  defp put_older_release_twin! do
    twin_digest = put_twin_bundle!()

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_old_index, %{
      "schema_version" => 1,
      "plugins" => [twin_entry("v1.0.0", twin_digest)]
    })
  end

  defp put_twin_bundle! do
    manifest_yaml =
      @manifest_yaml
      |> String.replace("live-first-party-plugin", "live-twin-plugin")
      |> String.replace("Live First-party Plugin", "Live Twin Plugin")

    manifest = %{@manifest | "id" => "live-twin-plugin", "name" => "Live Twin Plugin"}

    {:ok, {_name, twin_bundle}} =
      :zip.create(~c"live-twin-plugin.zip", [{~c"plugin.yaml", manifest_yaml}, {~c"plugin.wasm", @wasm}], [:memory])

    signature =
      manifest
      |> UploadSignature.verification_payload(Storage.sha256(@wasm))
      |> then(&:crypto.sign(:eddsa, :none, &1, [Process.get(:live_first_party_private_key), :ed25519]))
      |> Base.encode64()

    original_bundle = Application.get_env(:serviceradar_web_ng, :plugin_live_test_twin_bundle)
    original_signature = Application.get_env(:serviceradar_web_ng, :plugin_live_test_twin_signature)

    on_exit(fn ->
      restore_env(:plugin_live_test_twin_bundle, original_bundle)
      restore_env(:plugin_live_test_twin_signature, original_signature)
    end)

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_twin_bundle, twin_bundle)

    Application.put_env(:serviceradar_web_ng, :plugin_live_test_twin_signature, %{
      "algorithm" => "ed25519",
      "key_id" => "live-test",
      "signature" => signature
    })

    Storage.sha256(twin_bundle)
  end

  defp twin_entry(release_tag, digest) do
    %{
      "plugin_id" => "live-twin-plugin",
      "name" => "Live Twin Plugin",
      "version" => "2.0.0",
      "bundle_url" => "https://github.com/carverauto/serviceradar/releases/download/#{release_tag}/live-twin-plugin.zip",
      "upload_signature_url" =>
        "https://github.com/carverauto/serviceradar/releases/download/#{release_tag}/live-twin-plugin.upload-signature.json",
      "bundle_digest" => digest
    }
  end

  defp render_per_plugin_release_request(conn, repository) do
    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv, 5_000)

    lv
    |> form("form[phx-change='select_first_party_release']", %{release_tag: "beta-sensor-v0.2.0"})
    |> render_change()

    assert has_element?(lv, "#select-plugin-release-form option[value='beta-sensor-v0.2.0'][selected]")
    refute has_element?(lv, "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='alpha-sensor']")
    lv
  end

  defp create_approved_package_version!(actor, plugin_id, version, opts \\ []) do
    ensure_plugin!(actor, plugin_id)

    attrs =
      maybe_put_create_attr(
        %{
          plugin_id: plugin_id,
          name: "Live #{plugin_id}",
          version: version,
          entrypoint: "run_check",
          runtime: "wasi-preview1",
          outputs: "serviceradar.plugin_result.v1",
          manifest: package_manifest(plugin_id, version),
          config_schema: %{},
          display_contract: %{},
          signature: %{},
          source_type: :github,
          source_repo_url: @repo_url,
          source_commit: "test-#{plugin_id}-#{version}",
          content_hash: "sha256:#{plugin_id}-#{version}"
        },
        :producer_schedules,
        Keyword.get(opts, :producer_schedules)
      )

    assert package =
             PluginPackage
             |> Ash.Changeset.for_create(:create, attrs, actor: actor)
             |> Ash.create!()

    assert {:ok, approved} = Packages.approve(package.id, %{}, actor: actor)
    approved
  end

  defp maybe_put_create_attr(attrs, _key, nil), do: attrs
  defp maybe_put_create_attr(attrs, key, value), do: Map.put(attrs, key, value)

  defp ensure_plugin!(actor, plugin_id) do
    existing =
      Plugin
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(plugin_id == ^plugin_id)
      |> Ash.read_one!(actor: actor)

    existing ||
      Plugin
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: plugin_id,
          name: "Live #{plugin_id}",
          description: "LiveView test plugin"
        },
        actor: actor
      )
      |> Ash.create!()
  end

  defp package_manifest(plugin_id, version) do
    %{
      "id" => plugin_id,
      "name" => "Live #{plugin_id}",
      "version" => version,
      "entrypoint" => "run_check",
      "runtime" => "wasi-preview1",
      "outputs" => "serviceradar.plugin_result.v1",
      "capabilities" => ["get_config"],
      "resources" => %{"requested_cpu_ms" => 1000, "requested_memory_mb" => 64}
    }
  end

  defp register_control_session!(agent_uid, partition_id) do
    assert {:ok, _pid} =
             ProcessRegistry.register(
               {:agent_control, partition_id, agent_uid, node()},
               %{
                 agent_id: agent_uid,
                 partition_id: partition_id,
                 gateway_node: node(),
                 capabilities: ["wasm"]
               }
             )

    assert_control_partition(agent_uid, partition_id, 40)
  end

  defp assert_control_partition(_agent_uid, _partition_id, 0), do: flunk("control-session partition did not converge")

  defp assert_control_partition(agent_uid, partition_id, attempts) do
    case AgentCommandBus.resolve_control_session_evidence(partition_id, agent_uid, nil) do
      {:ok, %{agent_id: ^agent_uid, partition_id: ^partition_id}} ->
        :ok

      _other ->
        Process.sleep(10)
        assert_control_partition(agent_uid, partition_id, attempts - 1)
    end
  end

  defp unregister_control_session!(partition_id, agent_uid) do
    :ok = ProcessRegistry.unregister({:agent_control, partition_id, agent_uid, node()})
    assert_control_session_absent(agent_uid, 40)
  end

  defp assert_control_session_absent(_agent_uid, 0), do: flunk("control-session removal did not converge")

  defp assert_control_session_absent(agent_uid, attempts) do
    case AgentCommandBus.resolve_control_session_evidence(agent_uid) do
      {:error, _reason} ->
        :ok

      _other ->
        Process.sleep(10)
        assert_control_session_absent(agent_uid, attempts - 1)
    end
  end

  defp quarantine_assignment!(assignment_id) do
    assignment_id = uuid_binary!(assignment_id)

    Repo.query!(
      "UPDATE platform.plugin_assignments SET enabled = false, partition_id = NULL WHERE id = $1",
      [assignment_id]
    )
  end

  defp legacy_unbound_row?(assignment_id) do
    assignment_id = uuid_binary!(assignment_id)

    result =
      Repo.query!(
        "SELECT enabled, partition_id FROM platform.plugin_assignments WHERE id = $1",
        [assignment_id]
      )

    result.rows == [[false, nil]]
  end

  defp uuid_binary!(uuid) do
    {:ok, binary} = Ecto.UUID.dump(uuid)
    binary
  end

  defp create_plugin_target_policy!(actor, package_id) do
    PluginTargetPolicy
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Legacy policy recovery #{System.unique_integer([:positive])}",
        plugin_package_id: package_id,
        input_definitions: [],
        params_template: %{},
        interval_seconds: 60,
        timeout_seconds: 10,
        enabled: true
      },
      actor: actor
    )
    |> Ash.create!()
  end

  defp create_assignment!(actor, agent_uid, package_id, opts \\ []) do
    source = Keyword.get(opts, :source, :manual)
    ensure_assignment_control_session!(agent_uid)

    assert {:ok, assignment} =
             Assignments.create(
               %{
                 agent_uid: agent_uid,
                 plugin_package_id: package_id,
                 source: source,
                 source_key: source_key(source),
                 policy_id: Keyword.get(opts, :policy_id, policy_id(source)),
                 enabled: true,
                 interval_seconds: 60,
                 timeout_seconds: 10,
                 params: %{},
                 permissions_override: %{},
                 resources_override: %{}
               },
               actor: creation_actor(actor, source)
             )

    assignment
  end

  # Policy-owned rows may only be written by a trusted system process
  # (AssignmentParams). Fixtures for them are created as system through the
  # same Assignments boundary; manual fixtures keep the caller's actor so
  # negative authorization assertions stay meaningful.
  defp creation_actor(_actor, source) when source in [:policy, "policy"], do: system_actor()
  defp creation_actor(actor, _source), do: actor

  defp ensure_assignment_control_session!(agent_uid) do
    case AgentCommandBus.resolve_control_session_evidence(agent_uid) do
      {:ok, %{agent_id: ^agent_uid}} ->
        :ok

      _ ->
        partition_id = "test"
        register_control_session!(agent_uid, partition_id)

        on_exit(fn ->
          _ = ProcessRegistry.unregister({:agent_control, partition_id, agent_uid, node()})
        end)
    end
  end

  defp upgraded_assignment!(actor, assignment_id) do
    assert {:ok, assignment} = Assignments.get(assignment_id, actor: actor)
    assignment
  end

  defp source_key(:policy), do: "policy:#{System.unique_integer([:positive])}"
  defp source_key(_source), do: nil

  defp policy_id(:policy), do: "policy-#{System.unique_integer([:positive])}"
  defp policy_id(_source), do: nil

  defp grant_permissions(user, permissions) do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Plugin recovery LiveView #{System.unique_integer([:positive])}",
          description: "Test profile for plugin recovery permissions",
          permissions: permissions
        },
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    updated =
      user
      |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: system_actor())
      |> Ash.update!()

    RBAC.clear_process_cache()
    RBAC.Cache.put(updated.id, %ServiceRadar.Identity.RBAC.AuthorizationContext{permissions: MapSet.new(permissions)})

    updated
  end

  defp remove_signing_secret do
    config = Application.fetch_env!(:serviceradar_web_ng, :plugin_storage)
    Application.put_env(:serviceradar_web_ng, :plugin_storage, Keyword.delete(config, :signing_secret))
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  # Builtin rows reject :update by design, so the fixture writes the row directly.
  defp put_builtin_repository!(public_key) do
    Repo.query!(
      """
      INSERT INTO platform.plugin_repositories
        (id, name, repo_url, artifact_kind, index_asset_name, signing_key_id,
         signing_public_key, enabled, builtin, is_default, inserted_at, updated_at)
      VALUES
        (gen_random_uuid(), 'ServiceRadar', $1, 'wasm_plugin',
         'serviceradar-wasm-plugin-index.json', 'live-test', $2, true, true, true, now(), now())
      ON CONFLICT (repo_url) DO UPDATE
        SET signing_key_id = EXCLUDED.signing_key_id,
            signing_public_key = EXCLUDED.signing_public_key,
            enabled = true,
            builtin = true,
            is_default = true
      """,
      [@repo_url, public_key]
    )
  end

  defp create_live_test_key_repository!(index_asset_name \\ "serviceradar-wasm-plugin-index.json", overrides \\ %{}) do
    %{"live-test" => public_key} =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    PluginRepository
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          name: "external",
          repo_url: @external_repo_url,
          index_asset_name: index_asset_name,
          signing_key_id: "live-test",
          signing_public_key: public_key,
          enabled: true
        },
        overrides
      ),
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp render_repository_catalog(conn, repository) do
    import_button =
      "button[phx-click='import_first_party_plugin'][phx-value-plugin-id='live-first-party-plugin']"

    {:ok, lv, _html} = live(conn, ~p"/admin/plugins/catalog")

    lv
    |> form("#select-first-party-repository-form", %{"repository_id" => repository.id})
    |> render_change()

    render_async(lv)
    assert has_element?(lv, import_button)
    {lv, import_button}
  end

  defp create_repository!(name, repo_url) do
    {public_key, _private_key} = :crypto.generate_key(:eddsa, :ed25519)

    PluginRepository
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        repo_url: repo_url,
        index_asset_name: "serviceradar-wasm-plugin-index.json",
        signing_key_id: "#{name}-signing-key",
        signing_public_key: Base.encode64(public_key),
        enabled: true
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  # A real first-party import always records the repository it came from, and the
  # catalog is scoped by that origin, so the default has to be the built-in repo
  # rather than nil -- a nil-origin package cannot be attributed to any
  # repository and is deliberately absent from every repository's catalog.
  defp find_installed_row(lv, selector) do
    Enum.reduce_while(1..1_000, :not_found, fn _page, _acc ->
      cond do
        has_element?(lv, selector) ->
          {:halt, :found}

        not has_element?(lv, "#installed-plugins-next-page:not([disabled])") ->
          {:halt, :not_found}

        true ->
          lv |> element("#installed-plugins-next-page") |> render_click()
          assert_patch(lv)
          {:cont, :not_found}
      end
    end)
  end

  defp create_replaced_catalog_package!(actor) do
    package = create_catalog_package!(actor, "v1.0.0", "live-replaced-plugin", "1.0.0")
    assert {:ok, replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: actor)
    replaced
  end

  defp store_foreign_copy_of_catalog_entry!(actor) do
    foreign_entry =
      index()["plugins"]
      |> hd()
      |> Map.merge(%{"plugin_id" => "live-foreign-plugin", "name" => "Live Foreign Plugin"})

    Application.put_env(
      :serviceradar_web_ng,
      :plugin_live_test_index,
      %{"schema_version" => 1, "plugins" => index()["plugins"] ++ [foreign_entry]}
    )

    create_catalog_package!(actor, "v2.0.0", "live-foreign-plugin", "2.0.0", @external_repo_url)
  end

  defp create_catalog_package!(actor, release_tag, plugin_id, version),
    do: create_catalog_package!(actor, release_tag, plugin_id, version, @repo_url)

  defp create_catalog_package!(actor, release_tag, plugin_id, version, source_repo_url) do
    ensure_plugin!(actor, plugin_id)

    assert package =
             PluginPackage
             |> Ash.Changeset.for_create(
               :create,
               %{
                 plugin_id: plugin_id,
                 name: "Live #{plugin_id}",
                 version: version,
                 entrypoint: "run_check",
                 runtime: "wasi-preview1",
                 outputs: "serviceradar.plugin_result.v1",
                 manifest: package_manifest(plugin_id, version),
                 config_schema: %{},
                 display_contract: %{},
                 signature: %{},
                 source_type: :first_party,
                 source_repo_url: source_repo_url,
                 source_release_tag: release_tag,
                 source_oci_ref: "registry.carverauto.dev/serviceradar/wasm-plugin-#{plugin_id}:#{release_tag}",
                 source_oci_digest: "sha256:#{plugin_id}-#{version}",
                 source_bundle_digest: Storage.sha256(bundle()),
                 content_hash: "sha256:#{plugin_id}-#{version}",
                 gpg_verified_at: DateTime.utc_now()
               },
               actor: actor
             )
             |> Ash.create!()

    package
  end
end
