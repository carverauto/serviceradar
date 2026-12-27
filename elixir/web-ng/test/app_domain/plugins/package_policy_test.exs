defmodule ServiceRadarWebNG.Plugins.PackagePolicyTest do
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Plugins
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.Plugins.Storage
  alias ServiceRadarWebNG.Plugins.UploadSignature

  @moduletag :web_ng_shared_fixture_db

  @github_repo_url "https://github.com/example-org/http-check"
  @github_wasm "github wasm payload"

  defmodule GitHubClient do
    @moduledoc false

    alias ServiceRadarWebNG.Plugins.PackagePolicyTest

    @sha String.duplicate("b", 40)

    def fetch_body(url, opts), do: get(url, opts)

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/example-org/http-check/commits/") ->
          verification =
            if Process.get(:github_commit_unsigned),
              do: %{"verified" => false, "reason" => "unsigned"},
              else: %{"verified" => true, "reason" => "valid", "signer" => %{"login" => "trusted-maintainer"}}

          {:ok, %Req.Response{status: 200, body: %{"sha" => @sha, "commit" => %{"verification" => verification}}}}

        String.contains?(url, "api.github.com/repos/example-org/http-check") ->
          {:ok, %Req.Response{status: 200, body: %{"default_branch" => "main"}}}

        String.ends_with?(url, "/#{@sha}/plugin.yaml") ->
          {:ok, %Req.Response{status: 200, body: Jason.encode!(PackagePolicyTest.manifest())}}

        String.ends_with?(url, "/#{@sha}/plugin.wasm") ->
          {:ok, %Req.Response{status: 200, body: Process.get(:github_wasm, PackagePolicyTest.github_wasm())}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end
  end

  @manifest %{
    "id" => "http-check",
    "name" => "HTTP Check",
    "version" => "1.0.0",
    "entrypoint" => "run_check",
    "outputs" => "serviceradar.plugin_result.v1",
    "capabilities" => ["submit_result"],
    "resources" => %{
      "requested_cpu_ms" => 1000,
      "requested_memory_mb" => 64
    },
    "permissions" => %{"allowed_domains" => []}
  }

  def manifest, do: @manifest
  def github_wasm, do: @github_wasm

  setup do
    original_policy = Application.get_env(:serviceradar_web_ng, :plugin_verification)

    on_exit(fn ->
      if is_nil(original_policy) do
        Application.delete_env(:serviceradar_web_ng, :plugin_verification)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_verification, original_policy)
      end
    end)

    :ok
  end

  test "blocks approval for github packages without gpg verification" do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: true,
      allow_unsigned_uploads: true
    )

    _plugin = create_plugin()
    package = create_package(%{source_type: :github, gpg_verified_at: nil})

    assert {:error, :verification_required} =
             Plugins.approve_package(package.id, %{}, scope: nil, approved_by: "admin")
  end

  test "blocks approval for github packages when trusted signers are not configured" do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: true,
      allow_unsigned_uploads: true,
      trusted_github_signers: []
    )

    _plugin = create_plugin()

    package =
      create_package(%{
        source_type: :github,
        gpg_verified_at: DateTime.utc_now(),
        gpg_key_id: "octo",
        signature: %{"signer" => "octo"}
      })

    assert {:error, :trusted_signers_not_configured} =
             Plugins.approve_package(package.id, %{}, scope: nil, approved_by: "admin")
  end

  test "blocks approval for github packages from untrusted signers" do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: true,
      allow_unsigned_uploads: true,
      trusted_github_signers: ["trusted-maintainer"]
    )

    _plugin = create_plugin()

    package =
      create_package(%{
        source_type: :github,
        gpg_verified_at: DateTime.utc_now(),
        gpg_key_id: "octo",
        signature: %{"signer" => "octo"}
      })

    assert {:error, :untrusted_signer} =
             Plugins.approve_package(package.id, %{}, scope: nil, approved_by: "admin")
  end

  test "blocks approval for github packages whose verified blob was replaced" do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: true,
      allow_unsigned_uploads: true,
      trusted_github_signers: ["trusted-maintainer"]
    )

    use_test_storage()
    _plugin = create_plugin()

    package =
      create_package(%{
        source_type: :github,
        content_hash: Storage.sha256("imported-wasm-binary"),
        gpg_verified_at: DateTime.utc_now(),
        gpg_key_id: "trusted-maintainer",
        signature: %{"signer" => "trusted-maintainer"}
      })

    assert {:ok, _updated} =
             Packages.upload_blob(package, "replacement-wasm-binary", actor: system_actor())

    assert {:error, :verification_required} =
             Plugins.approve_package(package.id, %{}, actor: system_actor(), approved_by: "admin")
  end

  test "approval refuses a package whose bytes changed after the policy check read it" do
    put_trusted_github_policy()
    use_test_storage()
    _plugin = create_plugin()
    read_before_upload = create_package(verified_github_attrs())

    assert {:ok, _replaced} =
             Packages.upload_blob(read_before_upload, "replacement-wasm-binary", actor: system_actor())

    assert {:error, :conflict} =
             Packages.approve(read_before_upload, %{}, actor: system_actor(), approved_by: "admin")

    current = Ash.get!(PluginPackage, read_before_upload.id, actor: system_actor())
    assert current.status == :staged
    assert current.approved_at == nil
  end

  for source <- [:upload, :github] do
    test "approval rejects a stale hash with unchanged verification for #{source}" do
      Application.put_env(:serviceradar_web_ng, :plugin_verification,
        require_gpg_for_github: false,
        allow_unsigned_uploads: true
      )

      use_test_storage()
      _plugin = create_plugin()
      package = create_package(%{source_type: unquote(source)})
      assert {:ok, first} = Packages.upload_blob(package, "first payload", actor: system_actor())
      stale = Ash.get!(PluginPackage, first.id, actor: system_actor())
      assert Packages.replaced_by_upload?(stale) == (unquote(source) == :github)

      assert {:ok, second} = Packages.upload_blob(first, "second payload", actor: system_actor())
      fields = [:gpg_key_id, :gpg_verified_at, :verification_status, :verification_error]
      assert Map.take(stale, fields) == Map.take(second, fields)
      assert {:error, :conflict} = Packages.approve(stale, %{}, actor: system_actor(), approved_by: "admin")
      assert Ash.get!(PluginPackage, first.id, actor: system_actor()).status == :staged
    end
  end

  test "replacing an upload clears legacy verification fields" do
    use_test_storage()
    _plugin = create_plugin()

    package =
      create_package(%{
        source_type: :upload,
        gpg_key_id: "legacy",
        gpg_verified_at: DateTime.utc_now(),
        verification_status: "legacy",
        verification_error: "legacy"
      })

    assert {:ok, updated} = Packages.upload_blob(package, "new payload", actor: system_actor())
    stored = Ash.get!(PluginPackage, updated.id, actor: system_actor())
    assert is_nil(stored.gpg_key_id)
    assert is_nil(stored.gpg_verified_at)
    assert is_nil(stored.verification_status)
    assert is_nil(stored.verification_error)
  end

  test "approval of an unchanged package read before the approval succeeds" do
    put_trusted_github_policy()
    _plugin = create_plugin()
    package = create_package(verified_github_attrs())

    assert {:ok, approved} = Packages.approve(package, %{}, actor: system_actor(), approved_by: "admin")
    assert approved.status == :approved
    assert approved.content_hash == package.content_hash
  end

  describe "importing a GitHub reference again" do
    setup do
      original_client = Application.get_env(:serviceradar_web_ng, :github_http_client)
      original_token = Application.get_env(:serviceradar_web_ng, :github_token)
      Application.put_env(:serviceradar_web_ng, :github_http_client, GitHubClient)
      Application.put_env(:serviceradar_web_ng, :github_token, "")

      Application.put_env(:serviceradar_web_ng, :plugin_verification,
        require_gpg_for_github: false,
        allow_unsigned_uploads: true
      )

      use_test_storage()
      _plugin = create_plugin()

      on_exit(fn ->
        restore_env(:github_http_client, original_client)
        restore_env(:github_token, original_token)
      end)

      :ok
    end

    for keys <- [:atom, :string] do
      test "github ignores caller verification status and error with #{keys} keys" do
        fields = %{verification_status: "caller", verification_error: "caller"}
        fields = if unquote(keys) == :atom, do: fields, else: Map.new(fields, fn {k, v} -> {Atom.to_string(k), v} end)
        assert {:ok, package} = Packages.create(Map.merge(github_import_attrs(), fields), actor: system_actor())
        stored = Ash.get!(PluginPackage, package.id, actor: system_actor())
        assert stored.verification_status == nil
        assert is_nil(stored.verification_error)
      end
    end

    test "restores a staged package whose bytes were replaced by upload when the import asks for it" do
      assert {:ok, imported} = Packages.create(github_import_attrs(), actor: system_actor())
      assert {:ok, replaced} = Packages.upload_blob(imported, "replacement wasm payload", actor: system_actor())
      assert replaced.gpg_verified_at == nil
      assert replaced.verification_status == "replaced_by_upload"

      assert {:ok, restored} = Packages.create(github_import_attrs(), actor: system_actor(), restore: true)

      assert restored.id == imported.id
      assert restored.content_hash == Storage.sha256(@github_wasm)
      assert restored.gpg_key_id == "trusted-maintainer"
      assert %DateTime{} = restored.gpg_verified_at
      assert restored.verification_status == nil
      assert {:ok, {:binary, @github_wasm}} = Storage.fetch_blob(restored.wasm_object_key)
    end

    test "an import that does not ask for a restore leaves a replaced package as it was" do
      assert {:ok, imported} = Packages.create(github_import_attrs(), actor: system_actor())
      assert {:ok, replaced} = Packages.upload_blob(imported, "replacement wasm payload", actor: system_actor())

      assert {:error, _reason} = Packages.create(github_import_attrs(), actor: system_actor())

      current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
      assert current.content_hash == replaced.content_hash
      assert current.verification_status == "replaced_by_upload"
      assert current.updated_at == replaced.updated_at
    end

    test "rejects another import over an unsigned package as a duplicate" do
      Process.put(:github_commit_unsigned, true)
      assert {:ok, imported} = Packages.create(github_import_attrs(), actor: system_actor())
      assert imported.gpg_verified_at == nil

      Process.put(:github_wasm, "other wasm payload")
      assert {:error, _reason} = Packages.create(github_import_attrs(), actor: system_actor(), restore: true)

      current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
      assert current.content_hash == Storage.sha256(@github_wasm)
      assert current.updated_at == imported.updated_at
      assert {:ok, {:binary, @github_wasm}} = Storage.fetch_blob(current.wasm_object_key)
    end

    test "leaves an identical package as it was" do
      assert {:ok, imported} = Packages.create(github_import_attrs(), actor: system_actor())

      assert {:error, _reason} = Packages.create(github_import_attrs(), actor: system_actor())

      current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
      assert current.updated_at == imported.updated_at
      assert current.gpg_verified_at == imported.gpg_verified_at
    end

    test "rejects an import for an intact verified package with other bytes as a duplicate" do
      assert {:ok, imported} = Packages.create(github_import_attrs(), actor: system_actor())

      other =
        imported
        |> Ash.Changeset.for_update(:update, %{content_hash: Storage.sha256("other wasm payload")}, actor: system_actor())
        |> Ash.update!()

      assert {:error, _reason} = Packages.create(github_import_attrs(), actor: system_actor(), restore: true)

      current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
      assert current.content_hash == other.content_hash
      assert current.gpg_verified_at == imported.gpg_verified_at
      assert current.updated_at == other.updated_at
    end

    test "leaves an approved package as it was" do
      assert {:ok, imported} = Packages.create(github_import_attrs(), actor: system_actor())
      assert {:ok, approved} = Packages.approve(imported, %{}, actor: system_actor(), approved_by: "admin")

      changed =
        approved
        |> Ash.Changeset.for_update(:update, %{content_hash: Storage.sha256("other wasm payload")}, actor: system_actor())
        |> Ash.update!()

      assert {:error, _reason} = Packages.create(github_import_attrs(), actor: system_actor(), restore: true)

      current = Ash.get!(PluginPackage, imported.id, actor: system_actor())
      assert current.status == :approved
      assert current.content_hash == changed.content_hash
    end
  end

  test "creating an uploaded package takes no verification result from the caller" do
    _plugin = create_plugin()

    assert {:ok, package} =
             Plugins.create_package(
               %{
                 plugin_id: "http-check",
                 name: "HTTP Check",
                 version: "1.0.0",
                 entrypoint: "run_check",
                 outputs: "serviceradar.plugin_result.v1",
                 manifest: @manifest,
                 source_type: :upload,
                 gpg_key_id: "example-key",
                 gpg_verified_at: DateTime.utc_now(),
                 verification_status: "verified",
                 verification_error: "none"
               },
               scope: Scope.for_user(admin_user_fixture())
             )

    assert package.source_type == :upload
    assert package.gpg_key_id == nil
    assert package.gpg_verified_at == nil
    assert package.verification_status == nil
    assert package.verification_error == nil
  end

  test "blocks assignments for non-approved packages" do
    _plugin = create_plugin()
    package = create_package(%{source_type: :upload})

    changeset =
      Ash.Changeset.for_create(PluginAssignment, :create, %{agent_uid: "agent-1", plugin_package_id: package.id},
        actor: system_actor()
      )

    assert {:error, error} = Ash.create(changeset)
    assert has_error?(error, :plugin_package_id)
  end

  test "blocks approval for uploaded packages when trusted signing keys are not configured" do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: false,
      allow_unsigned_uploads: false,
      trusted_upload_signing_keys: %{}
    )

    _plugin = create_plugin()
    package = create_package(%{source_type: :upload, content_hash: String.duplicate("a", 64)})

    assert {:error, :trusted_upload_signers_not_configured} =
             Plugins.approve_package(package.id, %{}, scope: nil, approved_by: "admin")
  end

  test "blocks approval for uploaded packages with dummy signature metadata" do
    {public_key, _private_key} = :crypto.generate_key(:eddsa, :ed25519)

    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: false,
      allow_unsigned_uploads: false,
      trusted_upload_signing_keys: %{"signer-1" => Base.encode64(public_key)}
    )

    _plugin = create_plugin()

    package =
      create_package(%{
        source_type: :upload,
        content_hash: String.duplicate("a", 64),
        signature: %{
          "algorithm" => "ed25519",
          "key_id" => "signer-1",
          "signature" => Base.encode64("fake-signature")
        }
      })

    assert {:error, :invalid_signature} =
             Plugins.approve_package(package.id, %{}, scope: nil, approved_by: "admin")
  end

  test "approves signed uploads when signature matches a trusted key" do
    {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
    content_hash = String.duplicate("b", 64)

    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: false,
      allow_unsigned_uploads: false,
      trusted_upload_signing_keys: %{"signer-1" => Base.encode64(public_key)}
    )

    _plugin = create_plugin()

    signature =
      @manifest
      |> UploadSignature.verification_payload(content_hash)
      |> then(&:crypto.sign(:eddsa, :none, &1, [private_key, :ed25519]))
      |> Base.encode64()

    package =
      create_package(%{
        source_type: :upload,
        content_hash: content_hash,
        signature: %{
          "algorithm" => "ed25519",
          "key_id" => "signer-1",
          "signature" => signature
        }
      })

    assert {:ok, approved} =
             Plugins.approve_package(package.id, %{}, actor: system_actor(), approved_by: "admin")

    assert approved.status == :approved
  end

  defp put_trusted_github_policy do
    Application.put_env(:serviceradar_web_ng, :plugin_verification,
      require_gpg_for_github: true,
      allow_unsigned_uploads: true,
      trusted_github_signers: ["trusted-maintainer"]
    )
  end

  defp verified_github_attrs do
    %{
      source_type: :github,
      content_hash: Storage.sha256("imported-wasm-binary"),
      gpg_verified_at: DateTime.utc_now(),
      gpg_key_id: "trusted-maintainer",
      signature: %{"signer" => "trusted-maintainer"}
    }
  end

  defp github_import_attrs do
    %{source_type: :github, source_repo_url: @github_repo_url, source_commit: ""}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp use_test_storage do
    original = Application.get_env(:serviceradar_web_ng, :plugin_storage)
    store_name = :"sr_package_policy_test_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: store_name,
      start: {ServiceRadarWebNG.PluginStorageTestClient, :start_link, [store_name]}
    })

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: ServiceRadarWebNG.PluginStorageTestClient,
      test_store: store_name
    )

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:serviceradar_web_ng, :plugin_storage)
      else
        Application.put_env(:serviceradar_web_ng, :plugin_storage, original)
      end
    end)
  end

  defp create_plugin do
    Plugin
    |> Ash.Changeset.for_create(
      :create,
      %{
        plugin_id: "http-check",
        name: "HTTP Check",
        description: "Test plugin"
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp create_package(attrs) do
    defaults = %{
      plugin_id: "http-check",
      name: "HTTP Check",
      version: "1.0.0",
      entrypoint: "run_check",
      outputs: "serviceradar.plugin_result.v1",
      manifest: @manifest,
      config_schema: %{},
      signature: %{}
    }

    PluginPackage
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), actor: system_actor())
    |> Ash.create!()
  end

  defp has_error?(%Ash.Error.Invalid{errors: errors}, field) do
    Enum.any?(errors, fn
      %Ash.Error.Changes.InvalidAttribute{field: ^field} -> true
      %Ash.Error.Changes.Required{field: ^field} -> true
      _ -> false
    end)
  end

  defp has_error?(_, _), do: false
end
