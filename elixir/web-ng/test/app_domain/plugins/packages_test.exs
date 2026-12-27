defmodule ServiceRadarWebNG.Plugins.PackagesTest do
  use ServiceRadarWebNG.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0, system_actor: 0]

  alias Oban.Job
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Plugins.BulkImport
  alias ServiceRadarWebNG.Plugins.FirstPartySyncWorker
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.Plugins.Repositories
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.Plugins.UploadSignature
  alias ServiceRadarWebNG.TestSupport.PublishedMessages

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @repo_url "https://github.com/carverauto/serviceradar"
  @bulk_repo "https://example.com/plugins/bulk-repo"
  # Synthetic registry URL for the periodic-sync worker tests: the worker only
  # syncs registered repositories, and the built-in row's production key cannot
  # sign test bundles, so these tests register this invented source instead.
  @worker_repo_url "https://github.com/carverauto/serviceradar-worker-test-registry"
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
  @first_party_manifest_yaml """
  id: first-party-dedupe
  name: First-party Dedupe
  version: 1.0.1
  entrypoint: run_check
  runtime: wasi-preview1
  outputs: serviceradar.plugin_result.v1
  capabilities:
    - get_config
  permissions:
    allowed_domains:
      - api.example.com
    allowed_networks:
      - 192.0.2.0/24
    allowed_ports:
      - 443
  resources:
    requested_cpu_ms: 1000
    requested_memory_mb: 64
  """
  @first_party_manifest %{
    "id" => "first-party-dedupe",
    "name" => "First-party Dedupe",
    "version" => "1.0.1",
    "entrypoint" => "run_check",
    "runtime" => "wasi-preview1",
    "outputs" => "serviceradar.plugin_result.v1",
    "capabilities" => ["get_config"],
    "permissions" => %{
      "allowed_domains" => ["api.example.com"],
      "allowed_networks" => ["192.0.2.0/24"],
      "allowed_ports" => [443]
    },
    "resources" => %{"requested_cpu_ms" => 1000, "requested_memory_mb" => 64}
  }
  # The grant approved for the version before the one the first-party fixture
  # imports: a strict superset of what that import requests.
  @approved_prior_grant %{
    "capabilities" => ["get_config", "submit_result"],
    "permissions" => %{
      "allowed_domains" => ["api.example.com", "status.example.com"],
      "allowed_networks" => ["192.0.2.0/24", "198.51.100.0/24"],
      "allowed_ports" => [443, 8443]
    },
    "resources" => %{"requested_cpu_ms" => 2000, "requested_memory_mb" => 128}
  }
  @first_party_wasm "first-party wasm payload"
  @second_plugin_wasm "first-party second wasm payload"

  defmodule FirstPartyPackagesClient do
    @moduledoc false

    alias ServiceRadarWebNG.Plugins.PackagesTest

    # Production fetches through ServiceRadar.HTTP.EgressClient (`fetch_body/2`);
    # translate that call onto the Req-style `get/2` clauses below.
    def fetch_body(url, opts), do: get(url, opts)

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases?per_page=") ->
          Process.put(
            :first_party_recent_release_requests,
            Process.get(:first_party_recent_release_requests, 0) + 1
          )

          if Process.get(:first_party_recent_releases_missing) do
            {:ok, %Req.Response{status: 404, body: ""}}
          else
            releases =
              if Process.get(:first_party_duplicate_releases) do
                [
                  PackagesTest.first_party_release("v1.0.2"),
                  PackagesTest.first_party_release("v1.0.1")
                ]
              else
                [PackagesTest.first_party_release()]
              end

            {:ok, %Req.Response{status: 200, body: releases}}
          end

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases/tags/v1.0.1") ->
          {:ok, %Req.Response{status: 200, body: PackagesTest.first_party_release("v1.0.1")}}

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases/tags/v1.0.2") ->
          if Process.get(:first_party_v1_0_2_unpublished) do
            {:ok, %Req.Response{status: 404, body: ""}}
          else
            {:ok, %Req.Response{status: 200, body: PackagesTest.first_party_release("v1.0.2")}}
          end

        # Worker-registry mirror of the two branches above: the periodic-sync
        # worker tests run against a test-owned repository row (the built-in
        # row's production key cannot sign test bundles), so discovery for
        # that URL must resolve here too. Download URLs come from the release
        # payloads and are served by the shared suffix branches below.
        String.contains?(
          url,
          "api.github.com/repos/carverauto/serviceradar-worker-test-registry/releases?per_page="
        ) ->
          Process.put(
            :first_party_recent_release_requests,
            Process.get(:first_party_recent_release_requests, 0) + 1
          )

          if Process.get(:first_party_recent_releases_missing) do
            {:ok, %Req.Response{status: 404, body: ""}}
          else
            {:ok, %Req.Response{status: 200, body: [PackagesTest.first_party_release()]}}
          end

        String.contains?(
          url,
          "api.github.com/repos/carverauto/serviceradar-worker-test-registry/releases/tags/v1.0.1"
        ) ->
          {:ok, %Req.Response{status: 200, body: PackagesTest.first_party_release("v1.0.1")}}

        Process.get(:first_party_oci) && String.ends_with?(url, "/serviceradar-wasm-plugin-index.json") ->
          tag = if String.contains?(url, "/v1.0.2/"), do: "v1.0.2", else: "v1.0.1"
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PackagesTest.first_party_oci_index(tag))}}

        String.ends_with?(url, ["/manifests/v1.0.1", "/manifests/v1.0.2"]) ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(PackagesTest.first_party_oci_manifest()),
             headers: %{"docker-content-digest" => [PackagesTest.first_party_oci_digest(Path.basename(url))]}
           }}

        String.ends_with?(
          url,
          ["/sha256-#{String.duplicate("c", 64)}.sig", "/sha256-#{String.duplicate("d", 64)}.sig"]
        ) ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(%{"schemaVersion" => 2, "layers" => []})}}

        String.ends_with?(url, "/v2/serviceradar/wasm-plugin-first-party-dedupe/blobs/sha256:bundle-layer") ->
          {:ok, %Req.Response{status: 200, body: PackagesTest.first_party_bundle()}}

        String.ends_with?(url, "/v2/serviceradar/wasm-plugin-first-party-dedupe/blobs/sha256:signature-layer") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PackagesTest.first_party_upload_signature())}}

        String.contains?(url, "/download/v1.0.2/serviceradar-wasm-plugin-index.json") ->
          index_tag = if Process.get(:first_party_v1_0_2_reuses_bundle), do: "v1.0.1", else: "v1.0.2"

          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(PackagesTest.first_party_index(index_tag))
           }}

        String.ends_with?(url, "/serviceradar-wasm-plugin-index.json") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PackagesTest.first_party_index())}}

        String.ends_with?(url, "/first-party-dedupe-v1.0.2.zip") ->
          {:ok, %Req.Response{status: 200, body: PackagesTest.first_party_bundle("v1.0.2")}}

        String.ends_with?(url, "/first-party-dedupe.zip") ->
          {:ok, %Req.Response{status: 200, body: PackagesTest.first_party_bundle()}}

        String.ends_with?(url, "/first-party-dedupe-v1.0.2.upload-signature.json") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(PackagesTest.first_party_upload_signature("v1.0.2"))
           }}

        String.ends_with?(url, "/first-party-second.zip") ->
          {:ok, %Req.Response{status: 200, body: PackagesTest.second_plugin_bundle()}}

        String.ends_with?(url, "/first-party-second.upload-signature.json") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PackagesTest.second_plugin_signature())}}

        String.ends_with?(url, "/first-party-dedupe.upload-signature.json") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: Jason.encode!(PackagesTest.first_party_upload_signature())
           }}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end
  end

  defmodule ReceiptCosignVerifier do
    @moduledoc false

    def verify(%{signature_manifest: %{}}), do: {:ok, Process.get(:first_party_transparency_receipt)}
  end

  setup do
    original = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    original_policy = Application.get_env(:serviceradar_web_ng, :plugin_verification)

    original_import_client =
      Application.get_env(:serviceradar_web_ng, :first_party_plugin_import_http_client)

    tmp = Path.join(System.tmp_dir!(), "sr-plugin-storage-#{System.unique_integer([:positive])}")
    store_name = :"sr_plugin_packages_test_#{System.unique_integer([:positive])}"
    {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
    {:ok, _store} = ServiceRadarWebNG.PluginStorageTestClient.start_link(store_name)

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: ServiceRadarWebNG.PluginStorageTestClient,
      test_store: store_name,
      signing_secret: "test-secret"
    )

    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: false,
      allow_unsigned_uploads: false,
      trusted_upload_signing_keys: %{"packages-test" => Base.encode64(public_key)}
    )

    Application.put_env(
      :serviceradar_web_ng,
      :first_party_plugin_import_http_client,
      FirstPartyPackagesClient
    )

    Process.put(:first_party_private_key, private_key)
    Process.put(:first_party_package_bundle, nil)
    Process.put(:first_party_package_signature, nil)
    Process.put(:first_party_duplicate_releases, false)
    Process.put(:first_party_recent_releases_missing, false)
    Process.put(:first_party_v1_0_2_reuses_bundle, false)
    Process.put(:first_party_v1_0_2_unpublished, false)
    Process.put(:first_party_extra_index_entries, [])
    Process.put(:first_party_recent_release_requests, 0)

    on_exit(fn ->
      File.rm_rf(tmp)

      if is_nil(original) do
        Application.delete_env(:serviceradar_web_ng, :plugin_storage)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_storage, original)
      end

      if is_nil(original_policy) do
        Application.delete_env(:serviceradar_web_ng, :plugin_verification)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_verification, original_policy)
      end

      if is_nil(original_import_client) do
        Application.delete_env(:serviceradar_web_ng, :first_party_plugin_import_http_client)
      else
        Application.put_env(
          :serviceradar_web_ng,
          :first_party_plugin_import_http_client,
          original_import_client
        )
      end
    end)

    :ok
  end

  test "upload_blob updates blob metadata when called with an actor" do
    _plugin = create_plugin()
    package = create_verified_package(Storage.sha256("imported-wasm-binary"))
    payload = "updated-wasm-binary"

    assert {:ok, updated} =
             Packages.upload_blob(package, payload, actor: system_actor())

    assert updated.wasm_object_key == Storage.object_key_for(package)
    assert updated.content_hash == Storage.sha256(payload)
    assert_replaced_by_upload(updated)
    assert Storage.blob_exists?(updated.wasm_object_key)
    assert {:ok, {:binary, ^payload}} = Storage.fetch_blob(updated.wasm_object_key)
  end

  test "create ignores caller-supplied wasm object keys" do
    _plugin = create_plugin()
    scope = Scope.for_user(admin_user_fixture())

    assert {:ok, package} =
             Packages.create(
               %{
                 plugin_id: "unifi-protect-camera",
                 name: "UniFi Protect Camera",
                 version: "0.1.0",
                 entrypoint: "run_check",
                 outputs: "serviceradar.plugin_result.v1",
                 manifest: @manifest,
                 config_schema: %{},
                 signature: %{},
                 wasm_object_key: "../../shared/other-package.wasm"
               },
               scope: scope
             )

    assert package.wasm_object_key in [nil, ""]
  end

  test "create stores normalized signal schemas from manifest metadata" do
    _plugin = create_plugin()
    scope = Scope.for_user(admin_user_fixture())

    signal_schema = %{
      "id" => "com.carverauto.unifi.event",
      "version" => "1.0.0",
      "signal_type" => "event",
      "payload_kind" => "ocsf_event",
      "payload_schema" => "schemas/unifi_event.schema.json",
      "display_contract" => "display/unifi_event.display.json",
      "display_contract_id" => "com.carverauto.unifi.event.display",
      "display_contract_version" => "1.0.0"
    }

    manifest = Map.put(@manifest, "signal_schemas", [signal_schema])

    assert {:ok, package} =
             Packages.create(
               %{
                 plugin_id: "unifi-protect-camera",
                 name: "UniFi Protect Camera",
                 version: "0.1.0",
                 entrypoint: "run_check",
                 outputs: "serviceradar.plugin_result.v1",
                 manifest: manifest,
                 config_schema: %{},
                 signature: %{}
               },
               scope: scope
             )

    assert [stored_schema] = package.signal_schemas
    assert stored_schema["id"] == "com.carverauto.unifi.event"
    assert stored_schema["display_contract"] == "display/unifi_event.display.json"
  end

  test "upload_blob_file writes to the canonical object key even if the package was poisoned" do
    _plugin = create_plugin()
    package = create_verified_package(Storage.sha256("imported-wasm-binary"))
    payload = "updated-wasm-binary"

    upload_path =
      Path.join(System.tmp_dir!(), "sr-plugin-upload-#{System.unique_integer([:positive])}.wasm")

    File.write!(upload_path, payload)

    on_exit(fn -> File.rm(upload_path) end)

    poisoned =
      package
      |> Ash.Changeset.for_update(
        :update,
        %{wasm_object_key: "plugins/other-package/1.0.0/shared.wasm"},
        actor: system_actor()
      )
      |> Ash.update!()

    assert {:ok, updated} =
             Packages.upload_blob_file(poisoned, upload_path, actor: system_actor())

    assert updated.wasm_object_key == Storage.object_key_for(package)
    assert updated.content_hash == Storage.sha256(payload)
    assert_replaced_by_upload(updated)
    assert Storage.blob_exists?(updated.wasm_object_key)
    refute Storage.blob_exists?("plugins/other-package/1.0.0/shared.wasm")
  end

  test "uploading the bytes the server verified keeps the package's verification" do
    _plugin = create_plugin()
    payload = "imported-wasm-binary"
    package = create_verified_package(Storage.sha256(payload))

    upload_path =
      Path.join(System.tmp_dir!(), "sr-plugin-upload-#{System.unique_integer([:positive])}.wasm")

    File.write!(upload_path, payload)

    on_exit(fn -> File.rm(upload_path) end)

    assert {:ok, from_binary} = Packages.upload_blob(package, payload, actor: system_actor())
    assert {:ok, from_file} = Packages.upload_blob_file(package, upload_path, actor: system_actor())

    for updated <- [from_binary, from_file] do
      assert updated.content_hash == package.content_hash
      assert updated.gpg_key_id == package.gpg_key_id
      assert updated.gpg_verified_at == package.gpg_verified_at
      assert updated.verification_status == package.verification_status
      assert updated.verification_error == package.verification_error
    end
  end

  for keys <- [:atom, :string] do
    test "first_party ignores caller verification status and error with #{keys} keys" do
      fields = %{verification_status: "caller", verification_error: "caller"}
      fields = if unquote(keys) == :atom, do: fields, else: Map.new(fields, fn {k, v} -> {Atom.to_string(k), v} end)
      assert {:ok, package} = Packages.create(Map.merge(first_party_import_attrs(), fields), actor: system_actor())
      stored = Ash.get!(PluginPackage, package.id, actor: system_actor())
      assert stored.verification_status == "verified"
      assert is_nil(stored.verification_error)
    end
  end

  test "a first-party import that asks for a restore restores the verified artifact an upload replaced" do
    assert {:ok, imported} = Packages.create(first_party_import_attrs(), actor: system_actor())
    assert imported.status == :staged

    assert {:ok, replaced} =
             Packages.upload_blob(imported, "replacement wasm payload", actor: system_actor())

    assert_replaced_by_upload(replaced)

    assert {:ok, restored} = Packages.create(first_party_import_attrs(), actor: system_actor(), restore: true)

    assert restored.id == imported.id
    assert restored.content_hash == Storage.sha256(@first_party_wasm)
    assert restored.gpg_key_id == imported.gpg_key_id
    assert %DateTime{} = restored.gpg_verified_at
    assert restored.verification_status == "verified"
    assert {:ok, {:binary, @first_party_wasm}} = Storage.fetch_blob(restored.wasm_object_key)
  end

  test "a restore of a replaced package that was reviewed meanwhile reports the package changed" do
    allow_unsigned_uploads()
    assert {:ok, imported} = Packages.create(first_party_import_attrs(), actor: system_actor())
    assert {:ok, replaced} = Packages.upload_blob(imported, "replacement wasm payload", actor: system_actor())
    assert {:ok, approved} = Packages.approve(replaced.id, %{}, actor: system_actor())

    assert {:error, :package_no_longer_staged} =
             Packages.create(first_party_import_attrs(), actor: system_actor(), restore: true)

    current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
    assert current.status == :approved
    assert current.updated_at == approved.updated_at
    assert current.content_hash == Storage.sha256("replacement wasm payload")
    assert_replaced_by_upload(current)
  end

  test "a first-party import that does not ask for a restore leaves a replaced package as it was" do
    assert {:ok, imported} = Packages.create(first_party_import_attrs(), actor: system_actor())

    assert {:ok, replaced} =
             Packages.upload_blob(imported, "replacement wasm payload", actor: system_actor())

    assert {:error, :replaced_by_upload} = Packages.create(first_party_import_attrs(), actor: system_actor())

    current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
    assert current.content_hash == Storage.sha256("replacement wasm payload")
    assert current.updated_at == replaced.updated_at
    assert_replaced_by_upload(current)
  end

  test "a first-party import whose blob write fails stores no package" do
    ServiceRadarWebNG.PluginStorageTestClient.fail_next_put(:storage_unavailable)

    assert {:error, :storage_unavailable} =
             Packages.create(first_party_import_attrs(), actor: system_actor())

    assert [] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
  end

  test "a first-party replacement whose blob write fails leaves the stored package as it was" do
    assert {:ok, imported} = Packages.create(first_party_import_attrs(), actor: system_actor())

    assert {:ok, replaced} =
             Packages.upload_blob(imported, "replacement wasm payload", actor: system_actor())

    ServiceRadarWebNG.PluginStorageTestClient.reject_next_put()

    assert {:error, {:jetstream, _}} =
             Packages.create(first_party_import_attrs(), actor: system_actor(), restore: true)

    current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
    assert current.content_hash == Storage.sha256("replacement wasm payload")
    assert current.updated_at == replaced.updated_at
    assert_replaced_by_upload(current)
    assert {:ok, {:binary, "replacement wasm payload"}} = Storage.fetch_blob(current.wasm_object_key)
    assert [_stored_chunk_id] = ServiceRadarWebNG.PluginStorageTestClient.chunk_ids()
  end

  test "sync_first_party_plugins deduplicates an already imported plugin/version/digest" do
    trusted_keys =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    opts = [
      actor: system_actor(),
      repo_url: @repo_url,
      index_asset_name: "serviceradar-wasm-plugin-index.json",
      github_token: "test-token",
      trusted_upload_signing_keys: trusted_keys,
      limit: 10
    ]

    assert {:ok, %{imported: 1, failed: []}} = Packages.sync_first_party_plugins(opts)

    assert {:ok, %{imported: 0, skipped: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts)

    packages = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
    assert [%PluginPackage{} = package] = packages
    assert package.source_type == :first_party
    assert package.source_repo_url == @repo_url
    assert package.source_release_tag == "v1.0.1"
    assert %DateTime{} = package.gpg_verified_at
    assert package.verification_status == "verified"
    assert package.source_bundle_digest == Storage.sha256(first_party_bundle())
    assert Storage.blob_exists?(package.wasm_object_key)
  end

  test "sync_first_party_plugins with only imports the listed entries and reports a requested entry not listed" do
    trusted_keys =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    opts = [
      actor: system_actor(),
      repo_url: @repo_url,
      index_asset_name: "serviceradar-wasm-plugin-index.json",
      github_token: "test-token",
      trusted_upload_signing_keys: trusted_keys,
      limit: 10
    ]

    only = [{"first-party-dedupe", "1.0.1", "v1.0.1"}, {"first-party-dedupe", "1.0.1", "v0.0.1"}]

    assert {:ok, %{imported: 1, failed: failed}} = Packages.sync_first_party_plugins(opts ++ [only: only])

    assert failed == [
             %{
               plugin_id: "first-party-dedupe",
               version: "1.0.1",
               release_tag: "v0.0.1",
               error: :not_listed_by_repository
             }
           ]

    assert [%PluginPackage{version: "1.0.1", source_release_tag: "v1.0.1"}] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
  end

  test "sync_first_party_plugins records the newer release when it reuses an identical artifact" do
    opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]

    assert {:ok, %{imported: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.1"])

    assert [%PluginPackage{} = original] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert original.source_metadata["import_index_asset_name"] == "serviceradar-wasm-plugin-index.json"
    Process.put(:first_party_v1_0_2_reuses_bundle, true)

    assert {:ok, %{imported: 0, skipped: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2", index_asset_name: "custom-index.json"])

    assert [%PluginPackage{} = package] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert package.id == original.id
    assert package.source_release_tag == "v1.0.2"
    assert package.source_bundle_digest == original.source_bundle_digest
    assert package.wasm_object_key == original.wasm_object_key
    assert package.source_metadata["release_tag"] == "v1.0.2"
    assert package.source_metadata["import_index_asset_name"] == "custom-index.json"
    assert package.source_metadata["verified_at"] == original.source_metadata["verified_at"]

    assert {:ok, %{imported: 0, skipped: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2", index_asset_name: "custom-index.json"])
  end

  test "re-importing a stored first-party package records its verified transparency receipt" do
    trust_suite_key_on_builtin_repository!()

    original_verifier = Application.get_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier)
    Application.put_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier, ReceiptCosignVerifier)

    on_exit(fn ->
      if is_nil(original_verifier) do
        Application.delete_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier)
      else
        Application.put_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier, original_verifier)
      end
    end)

    Process.put(:first_party_oci, true)
    Process.put(:first_party_transparency_receipt, %{"status" => "absent_allowlisted"})
    opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]

    assert {:ok, %{imported: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.1"])

    assert [%PluginPackage{} = created] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert created.source_metadata["transparency_receipt"] == %{"status" => "absent_allowlisted"}
    pre_receipt_metadata = Map.delete(created.source_metadata, "transparency_receipt")

    strip_receipt = fn package ->
      package
      |> Ash.Changeset.for_update(:update, %{source_metadata: pre_receipt_metadata}, actor: system_actor())
      |> Ash.update!()
    end

    strip_receipt.(created)

    verified = %{
      "status" => "verified",
      "log_id" => "synthetic-log",
      "log_index" => 7,
      "integrated_time" => 1_767_225_600
    }

    Process.put(:first_party_transparency_receipt, verified)

    assert {:ok, %PluginPackage{} = same_tag} =
             Packages.create(
               %{
                 source_type: :first_party,
                 repo_url: @repo_url,
                 release_tag: "v1.0.1",
                 plugin_id: "first-party-dedupe",
                 version: "1.0.1"
               },
               actor: system_actor()
             )

    assert same_tag.id == created.id
    assert same_tag.source_release_tag == "v1.0.1"
    assert same_tag.source_metadata == Map.put(pre_receipt_metadata, "transparency_receipt", verified)

    assert {:ok, approved} = Packages.approve(same_tag.id, %{}, actor: system_actor())
    chunks = ServiceRadarWebNG.PluginStorageTestClient.chunk_ids()
    later_receipt = Map.put(verified, "log_index", 8)
    Process.put(:first_party_transparency_receipt, later_receipt)
    Process.put(:first_party_v1_0_2_reuses_bundle, true)

    assert {:ok, %{imported: 0, skipped: 1, failed: []} = summary} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2"])

    repository = %{builtin: true, repo_url: @repo_url}
    recorded = FirstPartySyncWorker.sync_summary(summary, "v1.0.2", repository)
    declared_digest = Storage.sha256(first_party_bundle())
    assert recorded["exact_release"] == true

    assert [
             %{
               "plugin_id" => "first-party-dedupe",
               "version" => "1.0.1",
               "release_tag" => "v1.0.2",
               "bundle_digest" => ^declared_digest
             }
           ] = recorded["expected_packages"]

    assert {:ok, index} =
             BulkImport.index([%{plugin_id: "first-party-dedupe", version: "1.0.1"}], actor: system_actor())

    assert FirstPartySyncWorker.repository_already_synced?(
             Map.put(repository, :last_sync_summary, recorded),
             "v1.0.2",
             index
           )

    assert [%PluginPackage{} = retagged] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert retagged.id == created.id
    assert retagged.source_release_tag == "v1.0.2"
    assert retagged.status == :approved
    assert retagged.approved_at == approved.approved_at
    assert retagged.gpg_verified_at == approved.gpg_verified_at
    assert retagged.source_oci_ref == "registry.carverauto.dev/serviceradar/wasm-plugin-first-party-dedupe:v1.0.2"
    assert retagged.source_oci_digest == "sha256:" <> String.duplicate("d", 64)
    assert retagged.source_metadata["oci_digest"] == retagged.source_oci_digest
    assert retagged.source_metadata["transparency_receipt"] == later_receipt
    assert ServiceRadarWebNG.PluginStorageTestClient.chunk_ids() == chunks
  end

  test "identical bytes re-imported as a direct bundle drop the OCI provenance" do
    use_receipt_cosign_verifier()
    receipt = %{"status" => "verified", "log_id" => "synthetic-log", "log_index" => 3, "integrated_time" => 1_767_225_600}
    Process.put(:first_party_oci, true)
    Process.put(:first_party_transparency_receipt, receipt)
    opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]

    assert {:ok, %{imported: 1, failed: []}} = Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.1"])
    assert [%PluginPackage{} = created] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
    assert created.source_metadata["cosign_verified"] == true
    assert created.source_metadata["transparency_receipt"] == receipt
    assert created.source_oci_digest == "sha256:" <> String.duplicate("c", 64)

    Process.delete(:first_party_oci)
    Process.put(:first_party_v1_0_2_reuses_bundle, true)

    assert {:ok, %{imported: 0, skipped: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2"])

    assert [%PluginPackage{} = direct] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
    assert direct.id == created.id
    assert direct.source_release_tag == "v1.0.2"
    assert direct.source_metadata["cosign_verified"] == false
    refute Map.has_key?(direct.source_metadata, "transparency_receipt")
    refute Map.has_key?(direct.source_metadata, "oci_digest")
    assert direct.source_oci_digest == nil
    assert direct.source_oci_ref == "registry.carverauto.dev/serviceradar/wasm-plugin-first-party-dedupe:v1.0.1"
  end

  test "identical bytes re-imported as an OCI artifact record the OCI provenance" do
    use_receipt_cosign_verifier()
    opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]

    assert {:ok, %{imported: 1, failed: []}} = Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.1"])
    assert [%PluginPackage{} = created] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
    assert created.source_metadata["cosign_verified"] == false
    refute Map.has_key?(created.source_metadata, "transparency_receipt")
    assert created.source_oci_digest == nil

    receipt = %{"status" => "verified", "log_id" => "synthetic-log", "log_index" => 4, "integrated_time" => 1_767_225_600}
    Process.put(:first_party_oci, true)
    Process.put(:first_party_transparency_receipt, receipt)

    assert {:ok, %{imported: 0, skipped: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2"])

    assert [%PluginPackage{} = oci] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
    assert oci.id == created.id
    assert oci.source_release_tag == "v1.0.2"
    assert oci.source_metadata["cosign_verified"] == true
    assert oci.source_metadata["transparency_receipt"] == receipt
    assert oci.source_metadata["oci_digest"] == "sha256:" <> String.duplicate("d", 64)
    assert oci.source_oci_digest == "sha256:" <> String.duplicate("d", 64)
    assert oci.source_oci_ref == "registry.carverauto.dev/serviceradar/wasm-plugin-first-party-dedupe:v1.0.2"
  end

  test "provenance for identical bytes is not written onto a package replaced after it was read" do
    assert {:ok, imported} = Packages.create(first_party_import_attrs(), actor: system_actor())
    Process.put(:first_party_v1_0_2_reuses_bundle, true)

    other = %{
      content_hash: Storage.sha256("other wasm payload"),
      source_bundle_digest: Storage.sha256("other bundle payload"),
      source_release_tag: "v9.0.0",
      source_oci_ref: "registry.example.com/plugins/first-party-dedupe:v9.0.0",
      source_oci_digest: "sha256:" <> String.duplicate("e", 64),
      source_metadata: %{
        "release_tag" => "v9.0.0",
        "oci_ref" => "registry.example.com/plugins/first-party-dedupe:v9.0.0",
        "oci_digest" => "sha256:" <> String.duplicate("e", 64),
        "cosign_verified" => true,
        "transparency_receipt" => %{"status" => "verified", "log_id" => "synthetic-log", "log_index" => 9}
      }
    }

    replace_after_first_package_read(fn ->
      imported
      |> Ash.Changeset.for_update(:update, other, actor: system_actor())
      |> Ash.update!()
    end)

    assert {:error, :package_no_longer_staged} =
             Packages.create(%{first_party_import_attrs() | release_tag: "v1.0.2"}, actor: system_actor())

    current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
    assert current.content_hash == other.content_hash
    assert current.source_release_tag == "v9.0.0"
    assert current.source_oci_ref == other.source_oci_ref
    assert current.source_oci_digest == other.source_oci_digest
    assert current.source_metadata == other.source_metadata
  end

  for {path, prior?} <- [{"hold", false}, {"approval", true}] do
    test "an automatic #{path} decision is not written onto a package replaced while it was evaluated" do
      trust_suite_key_on_builtin_repository!()
      if unquote(prior?), do: approve_prior_version!(%{})

      replace_after_first_package_read(
        fn ->
          [staged] = Packages.list(%{"plugin_id" => "first-party-dedupe", "status" => "staged"}, actor: system_actor())

          staged
          |> Ash.Changeset.for_update(:update, other_artifact(), actor: system_actor())
          |> Ash.update!()
        end,
        :approved
      )

      assert {:error, :package_no_longer_staged} = Packages.create(first_party_import_attrs(), actor: system_actor())

      assert [current] =
               Enum.filter(
                 Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor()),
                 &(&1.version == "1.0.1")
               )

      assert current.status == :staged
      assert current.content_hash == other_artifact().content_hash
      assert current.source_release_tag == "v9.0.0"
      assert current.source_oci_ref == other_artifact().source_oci_ref
      assert current.source_oci_digest == other_artifact().source_oci_digest
      assert current.source_metadata == other_artifact().source_metadata
    end
  end

  test "reviewed bytes are kept by explicit import and sync" do
    trust_suite_key_on_builtin_repository!()

    assert {:ok, original} = Packages.create(first_party_import_attrs(), actor: system_actor())
    assert {:ok, approved} = Packages.approve(original.id, %{}, actor: system_actor())
    chunks = ServiceRadarWebNG.PluginStorageTestClient.chunk_ids()
    attrs = %{first_party_import_attrs() | release_tag: "v1.0.2"}
    assert {:error, :already_reviewed} = Packages.create(attrs, actor: system_actor(), restore: true)

    assert {:ok, %{imported: 0, skipped: 1, kept_reviewed: 1, failed: []}} =
             Packages.sync_first_party_plugins(actor: system_actor(), repo_url: @repo_url, release_tag: "v1.0.2")

    assert Ash.get!(PluginPackage, original.id, actor: system_actor()).updated_at == approved.updated_at
    assert ServiceRadarWebNG.PluginStorageTestClient.chunk_ids() == chunks
  end

  test "only explicit import replaces a staged artifact from another repository" do
    assert {:ok, original} = Packages.create(first_party_import_attrs(), actor: system_actor())

    foreign =
      original
      |> Ash.Changeset.for_update(:update, %{source_repo_url: "https://example.com/plugins/other"}, actor: system_actor())
      |> Ash.update!()

    opts = [actor: system_actor(), repo_url: @repo_url]

    assert {:ok, %{imported: 0, skipped: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.1"])

    assert {:ok, %{imported: 0, kept_other_repository: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2"])

    assert Ash.get!(PluginPackage, original.id, actor: system_actor()).updated_at == foreign.updated_at
    attrs = %{first_party_import_attrs() | release_tag: "v1.0.2"}
    assert {:ok, restored} = Packages.create(attrs, actor: system_actor(), restore: true)
    assert restored.source_repo_url == @repo_url
    assert restored.content_hash == Storage.sha256(first_party_wasm("v1.0.2"))
  end

  test "sync_first_party_plugins replaces an existing package for the same plugin version" do
    _plugin =
      Plugin
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: "first-party-dedupe",
          name: "First-party Dedupe",
          description: "Existing upload"
        },
        actor: system_actor()
      )
      |> Ash.create!()

    existing =
      PluginPackage
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: "first-party-dedupe",
          name: "First-party Dedupe",
          version: "1.0.1",
          entrypoint: "run_check",
          runtime: "wasi-preview1",
          outputs: "serviceradar.plugin_result.v1",
          manifest: @first_party_manifest,
          config_schema: %{},
          signature: %{},
          content_hash: Storage.sha256("old local wasm")
        },
        actor: system_actor()
      )
      |> Ash.create!()

    opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]

    assert {:ok, %{imported: 1, failed: []}} = Packages.sync_first_party_plugins(opts)

    assert [%PluginPackage{} = package] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert package.id == existing.id
    assert package.source_type == :first_party
    assert package.source_release_tag == "v1.0.1"
    assert package.source_bundle_digest == Storage.sha256(first_party_bundle())
    assert package.content_hash == Storage.sha256(@first_party_wasm)
    assert Storage.blob_exists?(package.wasm_object_key)
  end

  test "sync_first_party_plugins keeps newest release when plugin/version appears in older releases" do
    Process.put(:first_party_duplicate_releases, true)

    opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]

    assert {:ok, %{discovered: 2, import_ready: 1, imported: 1, failed: []}} =
             Packages.sync_first_party_plugins(opts)

    assert [%PluginPackage{} = package] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert package.source_release_tag == "v1.0.2"
    assert package.source_bundle_digest == Storage.sha256(first_party_bundle("v1.0.2"))
    assert package.content_hash == Storage.sha256(first_party_wasm("v1.0.2"))
  end

  test "admin sync imports nothing when the selected release is missing" do
    assert {:error, reason} =
             Packages.sync_first_party_plugins(
               actor: system_actor(),
               repo_url: @repo_url,
               release_tag: "v9.8.7"
             )

    assert reason =~ "Release tag v9.8.7 was not found"
    assert Process.get(:first_party_recent_release_requests) == 0
    assert [] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
  end

  test "a sync whose stored-package lookup fails returns the error and imports nothing" do
    Process.put(:first_party_extra_index_entries, [unreadable_entry()])

    assert {:error, _reason} =
             Packages.sync_first_party_plugins(actor: system_actor(), repo_url: @repo_url, release_tag: "v1.0.1")

    assert [] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
  end

  test "periodic first-party sync anchors discovery to the deployed release" do
    # The worker resolves signing keys from the registered repository row, and
    # the built-in row's production key cannot sign test bundles, so these
    # worker tests register their own test-owned row carrying this suite's
    # generated key. Signature verification itself still runs end to end.
    create_worker_registry!()

    original_release_version = System.get_env("SERVICERADAR_RELEASE_VERSION")
    System.put_env("SERVICERADAR_RELEASE_VERSION", "v1.0.1")

    on_exit(fn -> restore_system_env("SERVICERADAR_RELEASE_VERSION", original_release_version) end)

    assert :ok =
             FirstPartySyncWorker.perform(%Job{
               args: %{"force" => true, "repo_url" => @worker_repo_url, "limit" => 10}
             })

    assert Process.get(:first_party_recent_release_requests) == 0

    assert [%PluginPackage{} = package] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert package.source_release_tag == "v1.0.1"
  end

  test "periodic first-party sync falls back to recent releases when the deployed tag is unpublished" do
    # Test-owned registry row: see the anchoring test above.
    create_worker_registry!()

    original_release_version = System.get_env("SERVICERADAR_RELEASE_VERSION")
    System.put_env("SERVICERADAR_RELEASE_VERSION", "v1.4.51")

    on_exit(fn -> restore_system_env("SERVICERADAR_RELEASE_VERSION", original_release_version) end)

    assert :ok =
             FirstPartySyncWorker.perform(%Job{
               args: %{"force" => true, "repo_url" => @worker_repo_url, "limit" => 10}
             })

    assert Process.get(:first_party_recent_release_requests) >= 1

    assert [%PluginPackage{} = package] =
             Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

    assert package.source_release_tag == "v1.0.1"
  end

  test "periodic first-party sync does not fail the job when GitHub has no plugin catalog" do
    # Test-owned registry row: the worker only syncs registered repositories.
    create_worker_registry!()

    original_release_version = System.get_env("SERVICERADAR_RELEASE_VERSION")
    System.put_env("SERVICERADAR_RELEASE_VERSION", "v1.4.51")
    Process.put(:first_party_recent_releases_missing, true)

    on_exit(fn -> restore_system_env("SERVICERADAR_RELEASE_VERSION", original_release_version) end)

    assert :ok =
             FirstPartySyncWorker.perform(%Job{
               args: %{"force" => true, "repo_url" => @worker_repo_url, "limit" => 10}
             })

    assert Process.get(:first_party_recent_release_requests) >= 1
    assert [] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
  end

  describe "unattended sync of a release already synced" do
    setup do
      trust_suite_key_on_builtin_repository!()
      original_config = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import, [])
      on_exit(fn -> Application.put_env(:serviceradar_web_ng, :first_party_plugin_import, original_config) end)

      assert {:ok, %{imported: 1, failed: [], expected_packages: [imported_entry]}} =
               Packages.sync_first_party_plugins(actor: system_actor(), repo_url: @repo_url, release_tag: "v1.0.1")

      assert [%PluginPackage{} = intact] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())

      Application.put_env(
        :serviceradar_web_ng,
        :first_party_plugin_import,
        Keyword.merge(original_config, auto_sync_enabled: true, repo_url: @repo_url, sync_interval_seconds: 3_600)
      )

      %{intact: intact, imported_entry: imported_entry}
    end

    @offered_digest "sha256:" <> String.duplicate("a", 64)
    @other_digest "sha256:" <> String.duplicate("b", 64)
    @other_repo "https://example.com/plugins/other-repo"

    # {outcome, stored package standing for the entry: nil for the imported package itself}
    @covered_outcomes [
      {"imported", nil},
      {"already imported", %{source_bundle_digest: @offered_digest, source_release_tag: "v1.0.1"}},
      {"kept replaced",
       %{
         source_type: :github,
         source_repo_url: "https://github.com/example-org/other-plugin",
         verification_status: "replaced_by_upload"
       }},
      {"kept reviewed", %{source_bundle_digest: @other_digest, status: "approved"}},
      {"kept for another repository", %{source_bundle_digest: @other_digest, source_repo_url: @other_repo}},
      {"skipped for another repository", %{source_bundle_digest: @offered_digest, source_repo_url: @other_repo}}
    ]

    for {outcome, stored} <- @covered_outcomes do
      test "a release entry #{outcome} is not fetched while its package is stored and is fetched once it is deleted",
           ctx do
        {entries, package} =
          case unquote(Macro.escape(stored)) do
            nil ->
              {[ctx.imported_entry], ctx.intact}

            fields ->
              {[ctx.imported_entry, release_entry("first-party-sibling", @offered_digest)],
               store_release_sibling!("first-party-sibling", fields)}
          end

        record_builtin_sync_summary!(%{"expected_packages" => entries, "discovered" => 7})
        run_unattended_sync!()
        assert builtin_sync_summary()["discovered"] == 7

        Ash.destroy!(package, actor: system_actor())
        run_unattended_sync!()
        refute builtin_sync_summary()["discovered"] == 7
        assert [%PluginPackage{}] = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
      end
    end

    test "a release entry whose stored package from the same repository and release has another bundle is fetched",
         ctx do
      store_release_sibling!("first-party-sibling", %{source_bundle_digest: @other_digest, source_release_tag: "v1.0.1"})

      record_builtin_sync_summary!(%{
        "expected_packages" => [ctx.imported_entry, release_entry("first-party-sibling", @offered_digest)],
        "discovered" => 7
      })

      run_unattended_sync!()
      refute builtin_sync_summary()["discovered"] == 7
    end

    for {case_name, summary} <- [
          {"lists no expected packages", %{"discovered" => 7}},
          {"lists an empty set of expected packages", %{"expected_packages" => [], "discovered" => 7}}
        ] do
      test "is fetched when the recorded summary #{case_name}" do
        record_builtin_sync_summary!(unquote(Macro.escape(summary)))
        run_unattended_sync!()
        refute builtin_sync_summary()["discovered"] == 7
      end
    end

    for {case_name, change} <- [
          {"an expected entry has no stored package", :missing_entry},
          {"its entries came from the recent-release fallback", :fallback},
          {"it does not say whether its entries came from the exact release", :unknown_lookup}
        ] do
      test "is fetched when #{case_name}", ctx do
        summary =
          case unquote(change) do
            :missing_entry ->
              %{"expected_packages" => [ctx.imported_entry, release_entry("first-party-missing", @offered_digest)]}

            :fallback ->
              %{"expected_packages" => [ctx.imported_entry], "exact_release" => false}

            :unknown_lookup ->
              %{"expected_packages" => [ctx.imported_entry], "exact_release" => nil}
          end

        record_builtin_sync_summary!(Map.put(summary, "discovered", 7))
        run_unattended_sync!()
        refute builtin_sync_summary()["discovered"] == 7
      end
    end

    test "a release with an entry that lists no bundle digest is looked up again until that entry is imported",
         ctx do
      Ash.destroy!(ctx.intact, actor: system_actor())
      Process.put(:first_party_extra_index_entries, [second_plugin_entry(nil)])

      run_unattended_sync!()

      assert imported_package().source_release_tag == "v1.0.1"
      assert [] = Packages.list(%{"plugin_id" => "first-party-second"}, actor: system_actor())

      assert %{
               "status" => "success",
               "complete_release" => false,
               "left_out_entries" => [
                 %{"plugin_id" => "first-party-second", "reason" => "the release index lists no bundle digest"}
               ]
             } = builtin_sync_summary()

      Process.put(:first_party_extra_index_entries, [second_plugin_entry(Storage.sha256(second_plugin_bundle()))])
      run_unattended_sync!()

      assert [%PluginPackage{source_release_tag: "v1.0.1"}] =
               Packages.list(%{"plugin_id" => "first-party-second"}, actor: system_actor())

      assert %{"status" => "success", "complete_release" => true, "left_out_entries" => []} = builtin_sync_summary()
    end

    for {case_name, extra, reason} <- [
          {"an entry without a plugin id", :no_id, "the release index lists an entry without a plugin id"},
          {"an entry without a version", :no_version, "the release index lists an entry without a version"},
          {"two entries with the same plugin id and version and different digests", :conflicting_duplicate,
           "the release index lists this plugin id and version more than once"},
          {"two identical entries", :identical_duplicate,
           "the release index lists this plugin id and version more than once"},
          {"an entry without a bundle digest", :no_digest, "the release index lists no bundle digest"},
          {"an unavailable entry", :unavailable, "the release index lists no complete artifact location"},
          {"only valid entries", :none, nil}
        ] do
      test "an exact release whose index has #{case_name} next to a valid entry", ctx do
        Ash.destroy!(ctx.intact, actor: system_actor())
        valid = second_plugin_entry(Storage.sha256(second_plugin_bundle()))

        extra =
          case unquote(extra) do
            :no_id -> [Map.delete(valid, "plugin_id")]
            :no_version -> [Map.delete(valid, "version")]
            :conflicting_duplicate -> [valid, second_plugin_entry("sha256:" <> String.duplicate("e", 64))]
            :identical_duplicate -> [valid, valid]
            :no_digest -> [second_plugin_entry(nil)]
            :unavailable -> [Map.drop(valid, ["bundle_url", "upload_signature_url"])]
            :none -> []
          end

        Process.put(:first_party_extra_index_entries, extra)
        run_unattended_sync!()
        assert imported_package().source_release_tag == "v1.0.1"

        first_run = builtin_sync_summary()
        record_builtin_sync_summary!(Map.put(first_run, "discovered", 7))
        run_unattended_sync!()

        case unquote(reason) do
          nil ->
            assert %{"complete_release" => true, "left_out_entries" => []} = first_run
            assert builtin_sync_summary()["discovered"] == 7

          reason ->
            assert %{"complete_release" => false, "left_out_entries" => [%{"reason" => ^reason}]} = first_run
            refute builtin_sync_summary()["discovered"] == 7
        end
      end
    end

    test "an unattended run whose stored-package lookup fails records the failure and fails the job for a retry" do
      Process.put(:first_party_extra_index_entries, [unreadable_entry()])

      assert {:error, :partial_plugin_sync_failure} =
               FirstPartySyncWorker.perform(%Job{
                 args: %{"repo_url" => @repo_url, "release_tag" => "v1.0.1", "limit" => 10}
               })

      assert {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: system_actor())
      assert is_binary(repository.last_sync_error)
      assert %{"status" => "failed", "release_tag" => "v1.0.1"} = repository.last_sync_summary
    end

    test "after a run that fell back to recent releases, the next run looks the target release up and imports it" do
      Process.put(:first_party_v1_0_2_reuses_bundle, true)
      Process.put(:first_party_v1_0_2_unpublished, true)

      run_unattended_sync!("v1.0.2")
      assert Process.get(:first_party_recent_release_requests) >= 1
      assert %{"status" => "success", "release_tag" => "v1.0.2", "exact_release" => false} = builtin_sync_summary()
      assert imported_package().source_release_tag == "v1.0.1"

      Process.put(:first_party_v1_0_2_unpublished, false)
      run_unattended_sync!("v1.0.2")

      assert %{"status" => "success", "release_tag" => "v1.0.2", "exact_release" => true} = builtin_sync_summary()
      assert imported_package().source_release_tag == "v1.0.2"
    end
  end

  test "periodic first-party sync schedules a successor while the current job executes" do
    original_config = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import, [])

    Application.put_env(
      :serviceradar_web_ng,
      :first_party_plugin_import,
      Keyword.merge(original_config,
        auto_sync_enabled: true,
        repo_url: @repo_url,
        sync_release_limit: 10,
        sync_interval_seconds: 3_600
      )
    )

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :first_party_plugin_import, original_config)
    end)

    now = DateTime.utc_now()

    executing =
      %{}
      |> Job.new(worker: FirstPartySyncWorker, queue: :web_maintenance)
      |> Ecto.Changeset.change(
        state: "executing",
        attempt: 1,
        max_attempts: 3,
        attempted_at: now,
        inserted_at: now,
        scheduled_at: now
      )
      |> Repo.insert!()

    assert :ok = FirstPartySyncWorker.perform(%{executing | args: %{}})

    worker_jobs =
      Repo.all(
        from(job in Job,
          where: job.worker == ^inspect(FirstPartySyncWorker),
          order_by: [asc: job.id]
        )
      )

    successor = Enum.find(worker_jobs, &(&1.id != executing.id and &1.state == "scheduled"))

    assert successor,
           "expected a scheduled successor, got: #{inspect(Enum.map(worker_jobs, &{&1.id, &1.state, &1.conflict?}))}"

    refute successor.conflict?
    assert DateTime.after?(successor.scheduled_at, DateTime.utc_now())
  end

  describe "Import all decisions for packages older than the package list's default window" do
    test "a package an upload replaced is found and kept" do
      package = create_older_than_list_window!("bulk-window-replaced", "v1.0.0")
      assert {:ok, _replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: system_actor())

      entry = %{plugin_id: "bulk-window-replaced", version: "1.0.0", release_tag: "v2.0.0"}
      assert {:ok, index} = BulkImport.index([entry], actor: system_actor())

      assert %PluginPackage{id: id} = index[{"bulk-window-replaced", "1.0.0"}]
      assert id == package.id
      assert BulkImport.action(index, entry) == :kept_replaced
    end

    test "a package of the same release is found and skipped as already imported" do
      package = create_older_than_list_window!("bulk-window-duplicate", "v1.0.0")

      entry = %{
        bundle_digest: "abc",
        plugin_id: "bulk-window-duplicate",
        version: "1.0.0",
        release_tag: "v1.0.0",
        repo_url: @bulk_repo
      }

      assert {:ok, index} = BulkImport.index([entry], actor: system_actor())

      assert %PluginPackage{id: id} = index[{"bulk-window-duplicate", "1.0.0"}]
      assert id == package.id
      assert BulkImport.action(index, entry) == :already_imported
    end
  end

  # {stored package, its repository, its release, expected action, row shows it}
  @bulk_decision_table [
    {:none, nil, nil, :import, false},
    {:intact, @bulk_repo, "v1.0.0", :already_imported, true},
    {:intact, "HTTPS://example.com/plugins/bulk-repo.git/", "v1.0.0", :already_imported, true},
    {:intact, @bulk_repo, "v0.9.0", :import, false},
    {:intact, "https://example.com/plugins/other-repo", "v1.0.0", :skipped_other_repository, false},
    {:replaced, @bulk_repo, "v1.0.0", :kept_replaced, true},
    {:replaced, @bulk_repo, "v0.9.0", :kept_replaced, false},
    {:replaced, "https://example.com/plugins/other-repo", "v1.0.0", :kept_replaced, false},
    {:replaced_reviewed, @bulk_repo, "v1.0.0", :kept_reviewed, false},
    {:replaced_reviewed, @bulk_repo, "v0.9.0", :kept_reviewed, false},
    {:replaced_reviewed, "https://example.com/plugins/other-repo", "v1.0.0", :kept_reviewed, false}
  ]

  test "repository addresses compare equal after normalization" do
    base = "https://example.com/plugins/bulk-repo"
    dotted = "https://example.com/plugins.git/bulk-repo"

    for {left, right, same?} <- [
          {"HTTPS://EXAMPLE.COM/plugins/bulk-repo", base, true},
          {"https://example.com/plugins/bulk-repo/", base, true},
          {"https://example.com/plugins/bulk-repo///", base, true},
          {"https://example.com/plugins/bulk-repo.git", base, true},
          {"https://example.com/plugins/bulk-repo.git/", base, true},
          {dotted, base, false},
          {"https://example.com/plugins.git/bulk-repo/", dotted, true},
          {"https://example.com/plugins/other-repo", base, false}
        ] do
      assert {left, right, BulkImport.same_repository?(left, right)} == {left, right, same?}
    end
  end

  test "the Import all decision and the row package follow the decision table" do
    for {{state, repo_url, release_tag, expected_action, row_shows_package?}, row} <-
          Enum.with_index(@bulk_decision_table) do
      plugin_id = "bulk-decision-#{row}"

      entry = %{
        bundle_digest: "sha256:abc",
        plugin_id: plugin_id,
        version: "1.0.0",
        release_tag: "v1.0.0",
        repo_url: @bulk_repo
      }

      stored = store_for_bulk_decision(state, plugin_id, repo_url, release_tag)

      assert {:ok, index} = BulkImport.index([entry], actor: system_actor())
      shown = BulkImport.imported_package(index, entry)

      assert {row, BulkImport.action(index, entry)} == {row, expected_action}
      assert {row, shown && shown.id} == {row, if(row_shows_package?, do: stored.id)}
    end
  end

  test "the Import all lookup returns only the stored versions the catalog offers" do
    _plugin = create_plugin("bulk-lookup-versions")
    _other_plugin = create_plugin("bulk-lookup-other")

    [_older, offered, _newer] =
      for version <- ["1.0.0", "1.1.0", "1.2.0"] do
        "bulk-lookup-versions"
        |> create_package(version)
        |> Ash.Changeset.for_update(
          :update,
          %{source_bundle_digest: "abc", source_repo_url: @bulk_repo, source_release_tag: "v#{version}"},
          actor: system_actor()
        )
        |> Ash.update!()
      end

    entries = [
      %{
        plugin_id: "bulk-lookup-versions",
        version: "1.1.0",
        release_tag: "v1.1.0",
        repo_url: @bulk_repo,
        bundle_digest: "abc"
      },
      %{plugin_id: "bulk-lookup-other", version: "1.0.0", release_tag: "v1.0.0", repo_url: @bulk_repo}
    ]

    assert {:ok, index} = BulkImport.index(entries, actor: system_actor())

    assert Map.keys(index) == [{"bulk-lookup-versions", "1.1.0"}]

    assert %PluginPackage{id: id, status: :staged, source_release_tag: "v1.1.0"} =
             index[{"bulk-lookup-versions", "1.1.0"}]

    assert id == offered.id
    assert BulkImport.action(index, hd(entries)) == :already_imported
    assert BulkImport.action(index, List.last(entries)) == :import
  end

  describe "first-party auto-approval" do
    test "a version within the approved grant is approved automatically and audited" do
      trust_suite_key_on_builtin_repository!()
      prior = approve_prior_version!(%{})
      PublishedMessages.capture()

      assert {:ok, %{imported: 1, failed: []}} = sync_builtin_repository()

      package = imported_package()
      assert package.status == :approved
      assert package.approved_by == "system:first_party_auto_approval"
      assert package.approved_capabilities == ["get_config"]

      assert package.approved_permissions == %{
               "allowed_domains" => ["api.example.com"],
               "allowed_networks" => ["192.0.2.0/24"],
               "allowed_ports" => [443]
             }

      assert package.approved_resources == %{"requested_cpu_ms" => 1000, "requested_memory_mb" => 64}

      assert %{
               "decision" => "approved",
               "automatic" => true,
               "prior_package_id" => prior_id,
               "prior_version" => "1.0.0"
             } = package.source_metadata["auto_approval"]

      assert prior_id == prior.id

      audit = PublishedMessages.receive_audit_record(package.id)
      assert audit["unmapped"]["action"] == "auto_approve"
      assert audit["actor"]["user"]["uid"] == "system:first_party_plugin_auto_approval"

      assert %{"automatic" => true, "prior_version" => "1.0.0", "prior_package_id" => ^prior_id} =
               audit["unmapped"]["details"]
    end

    for {field, prior_grant} <- [
          {"capabilities", %{"capabilities" => ["submit_result"]}},
          {"allowed_domains", %{"permissions" => %{"allowed_domains" => ["status.example.com"]}}},
          {"allowed_networks", %{"permissions" => %{"allowed_networks" => ["198.51.100.0/24"]}}},
          {"allowed_ports", %{"permissions" => %{"allowed_ports" => [8443]}}},
          {"requested_memory_mb", %{"resources" => %{"requested_memory_mb" => 32}}}
        ] do
      test "a version that widens #{field} stays staged with the widened field recorded" do
        trust_suite_key_on_builtin_repository!()
        approve_prior_version!(unquote(Macro.escape(prior_grant)))

        assert {:ok, %{imported: 1, failed: []}} = sync_builtin_repository()

        package = imported_package()
        assert package.status == :staged

        assert %{"decision" => "held", "reason" => "grant_widened", "prior_version" => "1.0.0", "widened" => widened} =
                 package.source_metadata["auto_approval"]

        assert [unquote(field)] == Enum.map(widened, & &1["field"])
      end
    end

    test "a plugin's first version stays staged" do
      trust_suite_key_on_builtin_repository!()

      assert {:ok, %{imported: 1, failed: []}} = sync_builtin_repository()

      package = imported_package()
      assert package.status == :staged
      assert %{"decision" => "held", "reason" => "first_version"} = package.source_metadata["auto_approval"]
    end

    test "a package from a third-party repository stays staged" do
      create_worker_registry!()
      approve_prior_version!(%{})

      assert {:ok, %{imported: 1, failed: []}} =
               Packages.sync_first_party_plugins(actor: system_actor(), repo_url: @worker_repo_url, limit: 10)

      package = imported_package()
      assert package.source_repo_url == @worker_repo_url
      assert package.status == :staged
      assert %{"decision" => "held", "reason" => "not_first_party"} = package.source_metadata["auto_approval"]
    end

    test "automatic approval after an import approves nothing once the imported bytes changed" do
      trust_suite_key_on_builtin_repository!()
      approve_prior_version!(%{})
      allow_unsigned_uploads()
      original_upload = Application.get_env(:serviceradar_web_ng, :plugin_artifact_upload)
      on_exit(fn -> restore_app_env(:plugin_artifact_upload, original_upload) end)

      Application.put_env(:serviceradar_web_ng, :plugin_artifact_upload, fn metadata, _payload, _opts ->
        replace_once_during_import(metadata.attributes["package_id"])
        {:ok, :mirrored}
      end)

      assert {:ok, %{imported: 0, failed: [%{error: :package_no_longer_staged}]}} = sync_builtin_repository()

      package = imported_package()
      assert package.status == :staged
      assert package.content_hash == Storage.sha256("replacement wasm payload")
      assert package.approved_at == nil
      assert package.source_bundle_digest == Storage.sha256(first_party_bundle())
      assert package.source_release_tag == "v1.0.1"
      refute Map.has_key?(package.source_metadata, "auto_approval")
      assert_replaced_by_upload(package)
    end

    test "automatic approval approves nothing once the stored bundle changed under identical Wasm" do
      trust_suite_key_on_builtin_repository!()
      approve_prior_version!(%{})
      other_bundle = Storage.sha256("other bundle payload")

      replace_after_first_package_read(
        fn ->
          [staged] = Packages.list(%{"plugin_id" => "first-party-dedupe", "status" => "staged"}, actor: system_actor())

          staged
          |> Ash.Changeset.for_update(:update, %{source_bundle_digest: other_bundle}, actor: system_actor())
          |> Ash.update!()
        end,
        :approved
      )

      assert {:error, :package_no_longer_staged} = Packages.create(first_party_import_attrs(), actor: system_actor())

      package = imported_package()
      assert package.status == :staged
      assert package.approved_at == nil
      assert package.content_hash == Storage.sha256(first_party_wasm("v1.0.1"))
      assert package.source_bundle_digest == other_bundle
      refute Map.has_key?(package.source_metadata, "auto_approval")
    end

    test "an automatic approval that committed returns the approved package when its decision cannot be recorded" do
      trust_suite_key_on_builtin_repository!()
      approve_prior_version!(%{})

      Repo.query!("""
      ALTER TABLE platform.plugin_packages
        ADD CONSTRAINT packages_test_refuses_auto_approval
        CHECK (NOT jsonb_exists(source_metadata, 'auto_approval')) NOT VALID
      """)

      assert {:ok, %PluginPackage{status: :approved} = package} =
               Packages.create(first_party_import_attrs(), actor: system_actor())

      stored = Ash.get!(PluginPackage, package.id, actor: system_actor())
      assert stored.status == :approved
      refute Map.has_key?(stored.source_metadata, "auto_approval")
    end

    test "a sync leaves a package an upload replaced as it was, also for a newer release of its version" do
      trust_suite_key_on_builtin_repository!()
      approve_prior_version!(%{})
      original_config = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import, [])
      on_exit(fn -> Application.put_env(:serviceradar_web_ng, :first_party_plugin_import, original_config) end)

      Application.put_env(
        :serviceradar_web_ng,
        :first_party_plugin_import,
        Keyword.put(original_config, :auto_approve_within_grant, false)
      )

      opts = [actor: system_actor(), repo_url: @repo_url, limit: 10]
      assert {:ok, %{imported: 1, failed: []}} = Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.1"])
      assert {:ok, replaced} = Packages.upload_blob(imported_package(), "replacement wasm payload", actor: system_actor())

      Application.put_env(:serviceradar_web_ng, :first_party_plugin_import, original_config)
      Process.put(:first_party_v1_0_2_reuses_bundle, true)

      assert {:ok, %{imported: 0, skipped: 1, kept_replaced: 1, failed: []}} =
               Packages.sync_first_party_plugins(opts ++ [release_tag: "v1.0.2", restore: true])

      current = imported_package()
      assert current.id == replaced.id
      assert current.status == :staged
      assert current.approved_at == nil
      assert current.source_release_tag == "v1.0.1"
      assert current.content_hash == Storage.sha256("replacement wasm payload")
      assert_replaced_by_upload(current)
      assert {:ok, {:binary, "replacement wasm payload"}} = Storage.fetch_blob(current.wasm_object_key)

      assert {:ok, restored} = Packages.create(first_party_import_attrs(), actor: system_actor(), restore: true)
      assert restored.id == replaced.id
      assert restored.status == :approved
      assert restored.content_hash == Storage.sha256(@first_party_wasm)
      assert restored.verification_status == "verified"
    end

    test "a sync of the release already imported counts a package an upload replaced as kept" do
      trust_suite_key_on_builtin_repository!()
      approve_prior_version!(%{})
      original_config = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import, [])
      on_exit(fn -> Application.put_env(:serviceradar_web_ng, :first_party_plugin_import, original_config) end)

      Application.put_env(
        :serviceradar_web_ng,
        :first_party_plugin_import,
        Keyword.put(original_config, :auto_approve_within_grant, false)
      )

      opts = [actor: system_actor(), repo_url: @repo_url, limit: 10, release_tag: "v1.0.1"]
      assert {:ok, %{imported: 1, failed: []}} = Packages.sync_first_party_plugins(opts)
      assert {:ok, replaced} = Packages.upload_blob(imported_package(), "replacement wasm payload", actor: system_actor())

      assert {:ok, %{imported: 0, skipped: 1, kept_replaced: 1, failed: []}} =
               Packages.sync_first_party_plugins(opts)

      current = imported_package()
      assert current.id == replaced.id
      assert current.content_hash == Storage.sha256("replacement wasm payload")
      assert_replaced_by_upload(current)
    end

    test "turning auto-approval off leaves a version within the grant staged" do
      trust_suite_key_on_builtin_repository!()
      approve_prior_version!(%{})
      original_config = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import, [])

      Application.put_env(
        :serviceradar_web_ng,
        :first_party_plugin_import,
        Keyword.put(original_config, :auto_approve_within_grant, false)
      )

      on_exit(fn ->
        Application.put_env(:serviceradar_web_ng, :first_party_plugin_import, original_config)
      end)

      assert {:ok, %{imported: 1, failed: []}} = sync_builtin_repository()

      package = imported_package()
      assert package.status == :staged

      assert %{"decision" => "held", "reason" => "auto_approval_disabled"} =
               package.source_metadata["auto_approval"]
    end
  end

  test "approve keeps previously approved versions available for assignment upgrades" do
    plugin_id = "multi-approved-package-#{System.unique_integer([:positive])}"
    _plugin = create_plugin(plugin_id)
    old_package = create_package(plugin_id, "1.0.0")
    new_package = create_package(plugin_id, "1.0.1")

    assert {:ok, approved_old} = Packages.approve(old_package.id, %{}, actor: system_actor())
    assert approved_old.status == :approved

    assert {:ok, approved_new} = Packages.approve(new_package.id, %{}, actor: system_actor())
    assert approved_new.status == :approved

    reloaded_old =
      PluginPackage
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^old_package.id)
      |> Ash.read_one!(actor: system_actor())

    assert reloaded_old.status == :approved
    assert reloaded_old.denied_reason in [nil, ""]
  end

  test "approve does not disable existing assignments for older approved package versions" do
    plugin_id = "multi-enabled-package-assignment-#{System.unique_integer([:positive])}"
    agent_uid = "agent-multi-enabled-package-assignment-#{System.unique_integer([:positive])}"
    _plugin = create_plugin(plugin_id)
    old_package = create_package(plugin_id, "1.0.0")
    new_package = create_package(plugin_id, "1.0.1")

    assert {:ok, approved_old} = Packages.approve(old_package.id, %{}, actor: system_actor())

    # This test owns package approval behavior, not assignment creation. Insert
    # the already-existing row directly so the fixture does not dispatch an
    # unrelated asynchronous agent-config rebuild after the sandbox owner exits.
    assignment_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    assert {1, nil} =
             Repo.insert_all(
               "plugin_assignments",
               [
                 %{
                   id: Ecto.UUID.dump!(assignment_id),
                   agent_uid: agent_uid,
                   partition_id: "packages-test",
                   plugin_id: plugin_id,
                   plugin_package_id: Ecto.UUID.dump!(approved_old.id),
                   source: "manual",
                   enabled: true,
                   interval_seconds: 60,
                   timeout_seconds: 10,
                   params: %{},
                   permissions_override: %{},
                   resources_override: %{},
                   inserted_at: now,
                   updated_at: now
                 }
               ],
               prefix: "platform"
             )

    assert {:ok, approved_new} = Packages.approve(new_package.id, %{}, actor: system_actor())

    reloaded_assignment =
      PluginAssignment
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^assignment_id)
      |> Ash.read_one!(actor: system_actor())

    assert reloaded_assignment.enabled == true
    register_control_session!(agent_uid, "packages-test")

    assert {:error, error} =
             PluginAssignment
             |> Ash.Changeset.for_create(
               :create,
               %{
                 agent_uid: agent_uid,
                 plugin_package_id: approved_new.id,
                 enabled: true,
                 interval_seconds: 60,
                 timeout_seconds: 10,
                 params: %{}
               },
               actor: system_actor()
             )
             |> Ash.create()

    assert Exception.message(error) =~ "plugin is already enabled for this agent"
  end

  test "approve materializes inert plugin SNMP rows" do
    actor = system_actor()
    package = create_snmp_package()

    assert {:ok, approved} = Packages.approve(package.id, %{}, actor: actor)
    assert approved.status == :approved

    [profile] = snmp_profiles_for(package.id, actor)
    assert profile.enabled == false
    assert profile.plugin_package_id == package.id
    assert is_nil(profile.credential_secret_id)

    [template] = snmp_templates_for(package.id, actor)
    assert template.plugin_package_id == package.id
    assert template.vendor == "plugin"
  end

  test "revoke and restage disable operator-enabled plugin SNMP profiles" do
    actor = system_actor()
    package = create_snmp_package()

    assert {:ok, _} = Packages.approve(package.id, %{}, actor: actor)
    [profile] = snmp_profiles_for(package.id, actor)

    {:ok, _} =
      profile
      |> Ash.Changeset.for_update(:update, %{enabled: true}, actor: actor)
      |> Ash.update(actor: actor)

    assert {:ok, _} =
             Packages.revoke(package.id, %{denied_reason: "revoked"}, actor: actor)

    assert [%{enabled: false}] = snmp_profiles_for(package.id, actor)

    assert {:ok, restaged} = Packages.restage(package.id, actor: actor)
    assert restaged.status == :staged
    assert [%{enabled: false}] = snmp_profiles_for(package.id, actor)

    [profile] = snmp_profiles_for(package.id, actor)

    {:ok, _} =
      profile
      |> Ash.Changeset.for_update(:update, %{enabled: true}, actor: actor)
      |> Ash.update(actor: actor)

    assert {:ok, denied} =
             Packages.deny(package.id, %{denied_reason: "denied"}, actor: actor)

    assert denied.status == :denied
    assert [%{enabled: false}] = snmp_profiles_for(package.id, actor)
  end

  test "re-approving after revoke does not re-arm plugin SNMP profiles" do
    actor = system_actor()
    package = create_snmp_package()

    assert {:ok, _} = Packages.approve(package.id, %{}, actor: actor)
    [profile] = snmp_profiles_for(package.id, actor)

    {:ok, _} =
      profile
      |> Ash.Changeset.for_update(:update, %{enabled: true}, actor: actor)
      |> Ash.update(actor: actor)

    assert {:ok, _} =
             Packages.revoke(package.id, %{denied_reason: "revoked"}, actor: actor)

    assert {:ok, _} = Packages.restage(package.id, actor: actor)
    assert {:ok, _} = Packages.approve(package.id, %{}, actor: actor)
    assert [%{enabled: false}] = snmp_profiles_for(package.id, actor)
  end

  defp register_control_session!(agent_uid, partition_id) do
    if !ProcessRegistry.registry_present?() do
      start_supervised!(
        {Horde.Registry,
         name: ProcessRegistry.registry_name(),
         keys: :unique,
         members: :auto,
         delta_crdt_options: [sync_interval: 100, max_sync_size: 200]}
      )
    end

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

  def first_party_release(tag \\ "v1.0.1") do
    index_url =
      "https://github.com/carverauto/serviceradar/releases/download/#{tag}/serviceradar-wasm-plugin-index.json"

    %{
      "tag_name" => tag,
      "name" => "ServiceRadar #{tag}",
      "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/#{tag}",
      "assets" => [
        %{
          "name" => "serviceradar-wasm-plugin-index.json",
          "url" => index_url,
          "browser_download_url" => index_url
        },
        %{"name" => "custom-index.json", "url" => index_url, "browser_download_url" => index_url}
      ]
    }
  end

  def first_party_index(tag \\ "v1.0.1") do
    suffix = if tag == "v1.0.1", do: "", else: "-#{tag}"

    %{
      "schema_version" => 1,
      "plugins" => [
        %{
          "plugin_id" => "first-party-dedupe",
          "name" => "First-party Dedupe",
          "version" => "1.0.1",
          "bundle_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/#{tag}/first-party-dedupe#{suffix}.zip",
          "upload_signature_url" =>
            "https://github.com/carverauto/serviceradar/releases/download/#{tag}/first-party-dedupe#{suffix}.upload-signature.json",
          "bundle_digest" => Storage.sha256(first_party_bundle(tag)),
          "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-first-party-dedupe:v1.0.1"
        }
        | Process.get(:first_party_extra_index_entries, [])
      ]
    }
  end

  def second_plugin_bundle do
    case Process.get(:second_plugin_bundle) do
      nil ->
        path = Path.join(System.tmp_dir!(), "first-party-second-#{System.unique_integer([:positive])}.zip")

        try do
          {:ok, _zip} =
            :zip.create(String.to_charlist(path), [
              {~c"plugin.yaml", String.replace(@first_party_manifest_yaml, "first-party-dedupe", "first-party-second")},
              {~c"plugin.wasm", @second_plugin_wasm}
            ])

          payload = File.read!(path)
          Process.put(:second_plugin_bundle, payload)
          payload
        after
          File.rm(path)
        end

      payload ->
        payload
    end
  end

  def second_plugin_signature do
    signature =
      %{@first_party_manifest | "id" => "first-party-second"}
      |> UploadSignature.verification_payload(Storage.sha256(@second_plugin_wasm))
      |> then(&:crypto.sign(:eddsa, :none, &1, [Process.get(:first_party_private_key), :ed25519]))
      |> Base.encode64()

    %{"algorithm" => "ed25519", "key_id" => "packages-test", "signature" => signature}
  end

  def first_party_oci_digest("v1.0.2"), do: "sha256:" <> String.duplicate("d", 64)
  def first_party_oci_digest("v1.0.1"), do: "sha256:" <> String.duplicate("c", 64)

  def first_party_oci_index(tag) do
    %{
      "schema_version" => 1,
      "plugins" => [
        %{
          "plugin_id" => "first-party-dedupe",
          "name" => "First-party Dedupe",
          "version" => "1.0.1",
          "oci_ref" => "registry.carverauto.dev/serviceradar/wasm-plugin-first-party-dedupe:#{tag}",
          "oci_digest" => first_party_oci_digest(tag),
          "bundle_digest" => Storage.sha256(first_party_bundle())
        }
      ]
    }
  end

  def first_party_oci_manifest do
    %{
      "schemaVersion" => 2,
      "mediaType" => "application/vnd.oci.image.manifest.v1+json",
      "layers" => [
        %{"mediaType" => "application/zip", "digest" => "sha256:bundle-layer"},
        %{
          "mediaType" => "application/vnd.serviceradar.wasm-plugin.upload-signature.v1+json",
          "digest" => "sha256:signature-layer"
        }
      ]
    }
  end

  def first_party_bundle(tag \\ "v1.0.1") do
    cache_key = {:first_party_package_bundle, tag}

    case Process.get(cache_key) ||
           if(tag == "v1.0.1", do: Process.get(:first_party_package_bundle)) do
      nil ->
        path =
          Path.join(
            System.tmp_dir!(),
            "first-party-dedupe-#{System.unique_integer([:positive])}.zip"
          )

        try do
          {:ok, _zip} =
            :zip.create(String.to_charlist(path), [
              {~c"plugin.yaml", @first_party_manifest_yaml},
              {~c"plugin.wasm", first_party_wasm(tag)}
            ])

          payload = File.read!(path)
          Process.put(cache_key, payload)
          if tag == "v1.0.1", do: Process.put(:first_party_package_bundle, payload)
          payload
        after
          File.rm(path)
        end

      payload ->
        payload
    end
  end

  def first_party_wasm("v1.0.1"), do: @first_party_wasm
  def first_party_wasm(tag), do: "#{@first_party_wasm} #{tag}"

  def first_party_upload_signature(tag \\ "v1.0.1") do
    cache_key = {:first_party_package_signature, tag}

    case Process.get(cache_key) ||
           if(tag == "v1.0.1", do: Process.get(:first_party_package_signature)) do
      nil ->
        signature =
          @first_party_manifest
          |> UploadSignature.verification_payload(Storage.sha256(first_party_wasm(tag)))
          |> then(&:crypto.sign(:eddsa, :none, &1, [Process.get(:first_party_private_key), :ed25519]))
          |> Base.encode64()

        payload = %{
          "algorithm" => "ed25519",
          "key_id" => "packages-test",
          "signature" => signature
        }

        Process.put(cache_key, payload)
        if tag == "v1.0.1", do: Process.put(:first_party_package_signature, payload)
        payload

      payload ->
        payload
    end
  end

  defp store_for_bulk_decision(:none, _plugin_id, _repo_url, _release_tag), do: nil

  defp store_for_bulk_decision(state, plugin_id, repo_url, release_tag) do
    _plugin = create_plugin(plugin_id)

    package =
      plugin_id
      |> create_package("1.0.0")
      |> Ash.Changeset.for_update(
        :update,
        %{
          source_bundle_digest: "abc",
          source_type: :first_party,
          source_repo_url: repo_url,
          source_release_tag: release_tag
        },
        actor: system_actor()
      )
      |> Ash.update!()

    case state do
      :intact ->
        package

      :replaced ->
        assert {:ok, replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: system_actor())
        replaced

      :replaced_reviewed ->
        allow_unsigned_uploads()
        assert {:ok, replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: system_actor())
        assert {:ok, approved} = Packages.approve(replaced.id, %{}, actor: system_actor())
        approved
    end
  end

  defp create_older_than_list_window!(plugin_id, release_tag) do
    _plugin = create_plugin(plugin_id)

    package =
      plugin_id
      |> create_package("1.0.0")
      |> Ash.Changeset.for_update(
        :update,
        %{source_bundle_digest: "abc", source_repo_url: @bulk_repo, source_release_tag: release_tag},
        actor: system_actor()
      )
      |> Ash.update!()

    filler_id = "#{plugin_id}-filler"
    _filler_plugin = create_plugin(filler_id)
    for patch <- 1..Packages.default_list_limit(), do: create_package(filler_id, "0.0.#{patch}")

    refute Enum.any?(Packages.list(%{}, actor: system_actor()), &(&1.id == package.id))
    package
  end

  defp create_plugin(plugin_id \\ "unifi-protect-camera") do
    Plugin
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: plugin_id,
        name: "UniFi Protect Camera",
        description: "Test plugin"
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp create_package(plugin_id \\ "unifi-protect-camera", version \\ "0.1.0") do
    manifest = %{@manifest | "id" => plugin_id, "version" => version}

    PluginPackage
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: plugin_id,
        name: "UniFi Protect Camera",
        version: version,
        entrypoint: "run_check",
        outputs: "serviceradar.plugin_result.v1",
        manifest: manifest,
        config_schema: %{},
        signature: %{},
        source_type: :github,
        source_commit: "test-#{plugin_id}-#{version}"
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  # Every verification field holds a value, so a cleared one is observable.
  defp create_verified_package(content_hash) do
    create_package()
    |> Ash.Changeset.for_update(
      :update,
      %{
        content_hash: content_hash,
        gpg_key_id: "example-signer",
        gpg_verified_at: DateTime.utc_now(),
        verification_status: "verified",
        verification_error: "example note"
      },
      actor: system_actor()
    )
    |> Ash.update!()
  end

  defp first_party_import_attrs do
    %{
      source_type: :first_party,
      repo_url: @repo_url,
      release_tag: "v1.0.1",
      plugin_id: "first-party-dedupe",
      version: "1.0.1"
    }
  end

  defp assert_replaced_by_upload(package) do
    assert package.gpg_key_id == nil
    assert package.gpg_verified_at == nil
    assert package.verification_status == "replaced_by_upload"
    assert package.verification_error == nil
  end

  defp create_snmp_package do
    suffix = System.unique_integer([:positive])
    plugin_id = "snmp-req-pkg-#{suffix}"
    name = "SNMP Req #{suffix}"
    requirement = snmp_requirement()
    manifest = Map.merge(@manifest, %{"id" => plugin_id, "name" => name, "snmp_requirements" => [requirement]})

    create_plugin(plugin_id)

    PluginPackage
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: plugin_id,
        name: name,
        version: "0.1.0",
        entrypoint: "run_check",
        outputs: "serviceradar.plugin_result.v1",
        manifest: manifest,
        snmp_requirements: [requirement],
        config_schema: %{},
        signature: %{},
        source_type: :github,
        source_commit: "test-#{plugin_id}-0.1.0"
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp snmp_requirement do
    %{
      "name" => "clearpass-node-health",
      "description" => "Node health from CLEARPASS-MIB.",
      "category" => "system",
      "default_poll_interval_seconds" => 300,
      "target_hint" => "in:devices device_type:clearpass",
      "oids" => [
        %{
          "oid" => ".1.3.6.1.4.1.14823.1.6.1.1.1.1.1.16.0",
          "name" => "node_cpu_pct",
          "data_type" => "gauge"
        }
      ]
    }
  end

  defp snmp_profiles_for(package_id, actor) do
    {:ok, rows} =
      SNMPProfile
      |> Ash.Query.filter(plugin_package_id == ^package_id)
      |> Ash.read(actor: actor)

    rows
  end

  defp snmp_templates_for(package_id, actor) do
    {:ok, rows} =
      SNMPOIDTemplate
      |> Ash.Query.filter(plugin_package_id == ^package_id)
      |> Ash.read(actor: actor)

    rows
  end

  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)

  defp sync_builtin_repository do
    Packages.sync_first_party_plugins(actor: system_actor(), repo_url: @repo_url, limit: 10)
  end

  defp imported_package do
    packages = Packages.list(%{"plugin_id" => "first-party-dedupe"}, actor: system_actor())
    assert [%PluginPackage{} = package] = Enum.filter(packages, &(&1.version == "1.0.1"))
    package
  end

  # Approves version 1.0.0 of the fixture plugin with `@approved_prior_grant`
  # overridden by `changes`, so the 1.0.1 import has an approved grant to be
  # compared with.
  defp approve_prior_version!(changes) do
    plugin_id = "first-party-dedupe"
    _plugin = create_plugin(plugin_id)

    grant =
      Map.merge(@approved_prior_grant, changes, fn
        _key, current, override when is_map(current) -> Map.merge(current, override)
        _key, _current, override -> override
      end)

    package =
      PluginPackage
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: plugin_id,
          name: "First-party Dedupe",
          version: "1.0.0",
          entrypoint: "run_check",
          runtime: "wasi-preview1",
          outputs: "serviceradar.plugin_result.v1",
          manifest: Map.merge(%{@first_party_manifest | "version" => "1.0.0"}, grant),
          config_schema: %{},
          signature: %{},
          source_type: :github,
          source_commit: "test-#{plugin_id}-1.0.0"
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, approved} = Packages.approve(package.id, %{}, actor: system_actor())
    approved
  end

  # Approval verifies a first-party package against its repository's key. The
  # built-in row carries the production release key, which cannot sign test
  # bundles, so these tests give it this suite's key instead. Sandbox-rolled
  # back with the test.
  defp replace_once_during_import(package_id) do
    if Process.put(:replaced_during_import, true) != true do
      package = Ash.get!(PluginPackage, package_id, actor: system_actor())
      assert {:ok, _replaced} = Packages.upload_blob(package, "replacement wasm payload", actor: system_actor())
    end
  end

  defp allow_unsigned_uploads do
    config = Application.fetch_env!(:serviceradar_web_ng, :plugin_verification)
    Application.put_env(:serviceradar_web_ng, :plugin_verification, Keyword.put(config, :allow_unsigned_uploads, true))
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_app_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp store_release_sibling!(plugin_id, fields) do
    _plugin = create_plugin(plugin_id)
    {status, fields} = Map.pop(fields, :status)

    package =
      plugin_id
      |> create_package("1.0.0")
      |> Ash.Changeset.for_update(
        :update,
        Map.merge(%{source_type: :first_party, source_repo_url: @repo_url, source_release_tag: "v0.9.0"}, fields),
        actor: system_actor()
      )
      |> Ash.update!()

    if status do
      Repo.query!("UPDATE platform.plugin_packages SET status = $1 WHERE id = $2", [status, Ecto.UUID.dump!(package.id)])
    end

    package
  end

  defp record_builtin_sync_summary!(fields) do
    summary =
      Map.merge(
        %{
          "status" => "success",
          "release_tag" => "v1.0.1",
          "discovered" => 1,
          "imported" => 1,
          "skipped" => 0,
          "failed_count" => 0,
          "exact_release" => true,
          "complete_release" => true
        },
        fields
      )

    assert {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: system_actor())

    repository
    |> Ash.Changeset.for_update(:record_sync_success, %{last_sync_summary: summary}, actor: system_actor())
    |> Ash.update!()
  end

  defp builtin_sync_summary do
    assert {:ok, repository} = Repositories.get_by_repo_url(@repo_url, actor: system_actor())
    repository.last_sync_summary
  end

  defp run_unattended_sync!(release_tag \\ "v1.0.1") do
    assert :ok =
             FirstPartySyncWorker.perform(%Job{
               args: %{"repo_url" => @repo_url, "release_tag" => release_tag, "limit" => 10}
             })
  end

  defp second_plugin_entry(digest) do
    %{
      "plugin_id" => "first-party-second",
      "name" => "First-party Second",
      "version" => "1.0.1",
      "bundle_url" => "https://github.com/carverauto/serviceradar/releases/download/v1.0.1/first-party-second.zip",
      "upload_signature_url" =>
        "https://github.com/carverauto/serviceradar/releases/download/v1.0.1/first-party-second.upload-signature.json",
      "bundle_digest" => digest
    }
  end

  defp unreadable_entry do
    %{second_plugin_entry("sha256:" <> String.duplicate("f", 64)) | "plugin_id" => "first-party-\u0000unreadable"}
  end

  defp release_entry(plugin_id, digest) do
    %{
      "plugin_id" => plugin_id,
      "version" => "1.0.0",
      "release_tag" => "v1.0.1",
      "repo_url" => @repo_url,
      "bundle_digest" => digest
    }
  end

  defp other_artifact do
    %{
      content_hash: Storage.sha256("other wasm payload"),
      source_bundle_digest: Storage.sha256("other bundle payload"),
      source_release_tag: "v9.0.0",
      source_oci_ref: "registry.example.com/plugins/first-party-dedupe:v9.0.0",
      source_oci_digest: "sha256:" <> String.duplicate("e", 64),
      source_metadata: %{
        "release_tag" => "v9.0.0",
        "oci_ref" => "registry.example.com/plugins/first-party-dedupe:v9.0.0",
        "oci_digest" => "sha256:" <> String.duplicate("e", 64),
        "cosign_verified" => true,
        "transparency_receipt" => %{"status" => "verified", "log_id" => "synthetic-log", "log_index" => 9}
      }
    }
  end

  defp replace_after_first_package_read(replace, action \\ nil) do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}
    event = [:ash, PluginPackage |> Ash.Resource.Info.domain() |> Ash.Domain.Info.short_name(), :read, :stop]

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and metadata.resource == PluginPackage and (is_nil(action) or metadata.action == action) do
          :telemetry.detach(handler_id)
          replace.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp use_receipt_cosign_verifier do
    trust_suite_key_on_builtin_repository!()
    original_verifier = Application.get_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier)
    Application.put_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier, ReceiptCosignVerifier)
    on_exit(fn -> restore_app_env(:first_party_plugin_cosign_verifier, original_verifier) end)
  end

  defp trust_suite_key_on_builtin_repository! do
    %{"packages-test" => public_key} =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    assert {1, _rows} =
             Repo.update_all(
               from(repository in "plugin_repositories",
                 where: repository.builtin == true and repository.repo_url == ^@repo_url
               ),
               [set: [signing_key_id: "packages-test", signing_public_key: public_key]],
               prefix: "platform"
             )
  end

  # Registers the worker-test repository row carrying this suite's generated
  # signing key. Sandbox-rolled-back with the test; the built-in row keeps its
  # production key untouched.
  defp create_worker_registry! do
    %{"packages-test" => public_key} =
      :serviceradar_web_ng
      |> Application.fetch_env!(:plugin_verification)
      |> Keyword.fetch!(:trusted_upload_signing_keys)

    ServiceRadar.Plugins.PluginRepository
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "worker-test",
        repo_url: @worker_repo_url,
        index_asset_name: "serviceradar-wasm-plugin-index.json",
        signing_key_id: "packages-test",
        signing_public_key: public_key,
        enabled: true
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end
end
