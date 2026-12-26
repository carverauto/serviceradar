defmodule ServiceRadar.Credentials.CredentialRotationDbTest do
  use ServiceRadar.DataCase, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Ash.Error.Forbidden
  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialRotation
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Plugins.IntegrationCatalog
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.ReusableCredential
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  require Ash.Query

  @moduletag :integration

  @credential_permission "settings.credentials.manage"
  @system_actor SystemActor.system(:credential_rotation_db_test)

  # A scalar or template payload is the credential itself, so whitespace at
  # either end is part of the secret and must survive create and rotation.
  test "create and complete_rotation store the secret payload byte-for-byte" do
    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    payload = "  example-token-#{suffix}\t"
    rotated_payload = " example-rotated-#{suffix}\n"

    secret =
      NetworkCredentialSecret
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "exact-payload-#{suffix}",
          provider: "credential-exact-payload-#{suffix}",
          credential_kind: :api_token,
          secret_payload: payload,
          source_type: :internal_encrypted,
          metadata: %{}
        },
        actor: @system_actor
      )
      |> Ash.create!(actor: @system_actor)

    assert stored_payload!(secret) == payload

    secret
    |> Ash.Changeset.for_update(:start_rotation, %{}, actor: @system_actor)
    |> Ash.update!(actor: @system_actor)
    |> Ash.Changeset.for_update(:complete_rotation, %{secret_payload: rotated_payload},
      actor: @system_actor
    )
    |> Ash.update!(actor: @system_actor)

    assert stored_payload!(secret) == rotated_payload
  end

  test "create and complete_rotation write versions that carry no form of the payload" do
    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    rotated_payload = "example-rotated-#{suffix}"

    secret =
      CredentialIntegrationFixtures.secret!(
        actor: @system_actor,
        secret_payload: "example-token-#{suffix}"
      )

    secret
    |> Ash.Changeset.for_update(:start_rotation, %{}, actor: @system_actor)
    |> Ash.update!(actor: @system_actor)
    |> Ash.Changeset.for_update(:complete_rotation, %{secret_payload: rotated_payload},
      actor: @system_actor
    )
    |> Ash.update!(actor: @system_actor)

    changes =
      NetworkCredentialSecret.Version
      |> Ash.Query.filter(version_source_id == ^secret.id)
      |> Ash.read!(actor: @system_actor)
      |> Map.new(&{&1.version_action_name, &1.changes})

    # The versions still record the change itself.
    assert %{create: %{"name" => name}, complete_rotation: %{"last_rotated_at" => rotated_at}} =
             changes

    assert name == secret.name
    assert is_binary(rotated_at)

    for {action, recorded} <- changes, key <- ["secret_payload", "encrypted_secret_payload"] do
      refute Map.has_key?(recorded, key), "#{action} version carries #{key}"
    end
  end

  test "default rotation path refreshes authority and descriptor, backfills legacy metadata, and redacts secret material" do
    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    provider = "credential-rotation-db-#{suffix}"
    plugin_id = "credential-rotation-db-plugin-#{suffix}"
    password_marker = "rotation-db-secret-marker-#{suffix}"
    legacy_password = "rotation-db-legacy-password-#{suffix}"
    due_at = DateTime.shift(DateTime.utc_now(), day: 1)

    package = approved_descriptor_fixture!(plugin_id, provider)
    user = credential_manager!(suffix)
    human_actor = human_actor(user)

    secret =
      NetworkCredentialSecret
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "legacy-rotation-secret-#{suffix}",
          provider: provider,
          credential_kind: :username_password,
          username: "legacy-user",
          secret_payload: legacy_password,
          source_type: :internal_encrypted,
          next_rotation_due_at: due_at,
          metadata: %{}
        },
        actor: @system_actor
      )
      |> Ash.create!(actor: @system_actor)

    assert {:ok, catalog_profile} =
             IntegrationCatalog.profile_for(provider, actor: @system_actor)

    assert catalog_profile["plugin_id"] == plugin_id
    assert catalog_profile["plugin_package_id"] == package.id
    assert catalog_profile["plugin_version"] == package.version

    # `:by_id_with_secret` is the one read that selects the ciphertext. Its
    # policy is a filter, so a credential manager gets no row, not an error.
    manager_secret_read =
      NetworkCredentialSecret
      |> Ash.Query.for_read(:by_id_with_secret, %{id: secret.id}, actor: human_actor)
      |> Ash.read_one(actor: human_actor)

    refute match?({:ok, %NetworkCredentialSecret{}}, manager_secret_read)

    assert {:error, %Forbidden{}} =
             secret
             |> Ash.Changeset.for_update(:start_rotation, %{}, actor: human_actor)
             |> Ash.update(actor: human_actor)

    # Cached caller authority is deliberately false. The production boundary
    # must reload this persisted user's current role profile before acting.
    stale_scope = %{
      user: %{id: user.id, role: :viewer},
      permissions: MapSet.new(["forged.stale.permission"])
    }

    {{:ok, rotated}, log} =
      with_log(fn ->
        CredentialRotation.rotate(
          secret,
          %{"username" => "replacement-user", "password" => password_marker},
          stale_scope
        )
      end)

    assert rotated.rotation_state == :active
    assert rotated.username == "replacement-user"
    assert DateTime.compare(rotated.next_rotation_due_at, due_at) == :eq
    assert rotated.metadata["credential_descriptor"] == "package_manifest.v1"
    assert rotated.metadata["auth_method"] == "username_password"
    assert rotated.metadata["plugin_id"] == plugin_id
    assert rotated.metadata["plugin_version"] == package.version
    assert is_nil(rotated.last_rotation_failure_message)
    refute log =~ password_marker

    assert {:ok, %{value: ^password_marker}} =
             SecretBroker.resolve_network_credential_secret(secret.id, actor: @system_actor)

    assert_ciphertext_and_audits_are_redacted!(secret.id, password_marker, legacy_password)
  end

  test "rotating an SNMPv1 community keeps v1 unless the rotation names a version" do
    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    scope = suffix |> credential_manager!() |> human_actor()

    {:ok, secret} =
      ReusableCredential.create(:v1, "rotation-v1-#{suffix}", %{community: "v1-before"},
        actor: @system_actor
      )

    assert {:ok, _rotated} =
             CredentialRotation.rotate(
               secret,
               %{"community" => "v1-after", "version" => ""},
               scope
             )

    assert %{version: :v1, community: "v1-after"} = job_reference_credential(secret)

    assert {:ok, _rotated} =
             CredentialRotation.rotate(
               secret,
               %{"community" => "v2c-after", "version" => "v2c"},
               scope
             )

    assert %{version: :v2c, community: "v2c-after"} = job_reference_credential(secret)
  end

  defp job_reference_credential(secret) do
    CredentialResolver.build_credential(
      %{version: nil, credential_secret_id: secret.id},
      @system_actor
    )
  end

  test "awx.ping records token expiry, fires rotation reminder when near expiry, and reports auth_failed when expired" do
    alias ServiceRadar.Automation.Ansible.Controller
    alias ServiceRadar.Automation.Ansible.EventIngestor
    alias ServiceRadar.Edge.AgentCommand

    suffix = Integer.to_string(System.unique_integer([:positive, :monotonic]))
    near_expiry = DateTime.utc_now() |> DateTime.shift(day: 5) |> DateTime.truncate(:microsecond)

    secret =
      NetworkCredentialSecret
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "awx-sync-token-#{suffix}",
          provider: "awx",
          credential_kind: :api_token,
          secret_payload: "awx-token-secret-#{suffix}",
          source_type: :internal_encrypted,
          last_rotated_at: DateTime.shift(DateTime.utc_now(), day: -85),
          next_rotation_due_at: nil,
          metadata: %{
            "credential_descriptor" => "package_manifest.v1",
            "auth_method" => "api_token",
            "plugin_id" => "awx",
            "plugin_version" => "0.1.22"
          }
        },
        actor: @system_actor
      )
      |> Ash.create!(actor: @system_actor)

    controller =
      Controller
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "AWX Controller #{suffix}",
          base_url: "https://awx.example.test",
          agent_id: "agent-awx-#{suffix}",
          enabled: false,
          sync_credential_secret_id: secret.id
        },
        actor: @system_actor
      )
      |> Ash.create!(actor: @system_actor)

    ping_cmd =
      AgentCommand
      |> Ash.Changeset.for_create(
        :create,
        %{
          command_type: "awx.ping",
          agent_id: controller.agent_id,
          context: %{"controller_id" => controller.id}
        },
        actor: @system_actor
      )
      |> Ash.create!(actor: @system_actor)

    assert :ok =
             EventIngestor.handle_command_result(%{
               command_type: "awx.ping",
               command_id: ping_cmd.id,
               result_payload: %{
                 "verb" => "awx.ping",
                 "ok" => true,
                 "version" => "24.6.1",
                 "active_node" => "awx-1",
                 "token_expires_at" => DateTime.to_iso8601(near_expiry)
               }
             })

    refreshed_secret =
      NetworkCredentialSecret
      |> Ash.Query.for_read(:by_id, %{id: secret.id}, actor: @system_actor)
      |> Ash.read_one!(actor: @system_actor)

    assert refreshed_secret.rotation_state == :rotation_due
    assert DateTime.compare(refreshed_secret.next_rotation_due_at, near_expiry) == :eq

    assert :ok =
             EventIngestor.handle_command_result(%{
               command_type: "awx.ping",
               command_id: ping_cmd.id,
               result_payload: %{
                 "verb" => "awx.ping",
                 "ok" => false,
                 "status" => "auth_failed",
                 "version" => "24.6.1",
                 "active_node" => "awx-1",
                 "error" => "AWX request failed: HTTP 401"
               }
             })

    refreshed_controller =
      Controller
      |> Ash.Query.for_read(:by_id, %{id: controller.id}, actor: @system_actor)
      |> Ash.read_one!(actor: @system_actor)

    assert refreshed_controller.status == :auth_failed
    assert refreshed_controller.last_health_summary =~ "401"
  end

  defp stored_payload!(secret) do
    NetworkCredentialSecret
    |> Ash.Query.for_read(:by_id_with_secret, %{id: secret.id}, actor: @system_actor)
    |> Ash.read_one!(actor: @system_actor)
    |> Ash.load!(:secret_payload, actor: @system_actor)
    |> Map.fetch!(:secret_payload)
  end

  defp credential_manager!(suffix) do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Credential rotation profile #{suffix}",
          description: "Current-authority fixture for credential rotation",
          permissions: [@credential_permission]
        },
        actor: @system_actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!(actor: @system_actor)

    User
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_argument(:password, "rotation-test-password-#{suffix}")
    |> Ash.Changeset.for_create(
      :create,
      %{
        email: "credential-rotation-#{suffix}@serviceradar.local",
        display_name: "Credential rotation #{suffix}",
        role: :viewer,
        role_profile_id: profile.id
      },
      actor: @system_actor
    )
    |> Ash.create!(actor: @system_actor)
  end

  defp human_actor(user) do
    %{
      id: user.id,
      role: user.role,
      permissions: MapSet.new([@credential_permission])
    }
  end

  defp approved_descriptor_fixture!(plugin_id, provider) do
    manifest = %{
      "id" => plugin_id,
      "name" => "Credential rotation DB fixture",
      "version" => "1.0.0",
      "entrypoint" => "run_check",
      "runtime" => "wasi-preview1",
      "capabilities" => ["submit_result"],
      "outputs" => "serviceradar.plugin_result.v1",
      "resources" => %{
        "requested_memory_mb" => 32,
        "requested_cpu_ms" => 100,
        "max_open_connections" => 1
      },
      "integrations" => %{
        "credential_profiles" => [rotation_profile(provider)],
        "inventory_sources" => []
      }
    }

    Plugin
    |> Ash.Changeset.for_create(
      :create,
      %{plugin_id: plugin_id, name: "Credential rotation DB fixture"},
      actor: @system_actor
    )
    |> Ash.create!(actor: @system_actor)

    package =
      PluginPackage
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: plugin_id,
          name: "Credential rotation DB fixture",
          version: "1.0.0",
          entrypoint: "run_check",
          runtime: "wasi-preview1",
          outputs: "serviceradar.plugin_result.v1",
          manifest: manifest,
          config_schema: %{},
          display_contract: %{},
          content_hash: "sha256:#{plugin_id}",
          signature: %{}
        },
        actor: @system_actor
      )
      |> Ash.create!(actor: @system_actor)

    package
    |> Ash.Changeset.for_update(:approve, %{approved_by: "credential-rotation-db-test"},
      actor: @system_actor
    )
    |> Ash.update!(actor: @system_actor)
  end

  defp rotation_profile(provider) do
    %{
      "provider" => provider,
      "label" => "Credential rotation DB fixture",
      "auth_methods" => [
        %{
          "id" => "username_password",
          "label" => "Username and password",
          "credential_kind" => "username_password",
          "fields" => [
            %{
              "id" => "username",
              "label" => "Username",
              "control" => "text",
              "required" => true,
              "secret" => false,
              "public" => true
            },
            %{
              "id" => "password",
              "label" => "Password",
              "control" => "password",
              "required" => true,
              "secret" => true,
              "public" => false
            }
          ],
          "payload" => %{
            "format" => "scalar",
            "field" => "password",
            "username_field" => "username"
          }
        }
      ],
      "purposes" => ["configuration_read"],
      "scope_types" => ["agent"],
      "supports_rules" => false,
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  defp assert_ciphertext_and_audits_are_redacted!(secret_id, marker, legacy_password) do
    dumped_id = Ecto.UUID.dump!(secret_id)

    %{rows: [[ciphertext]]} =
      SQL.query!(
        Repo,
        "SELECT encrypted_secret_payload FROM platform.network_credential_secrets WHERE id = $1",
        [dumped_id]
      )

    %{rows: [[versions]]} =
      SQL.query!(
        Repo,
        "SELECT coalesce(string_agg(to_jsonb(version)::text, ''), '') FROM platform.network_credential_secret_versions version WHERE version_source_id = $1",
        [dumped_id]
      )

    # Lifecycle events are published from the rotation action's transaction, so
    # they wait in the publish outbox until it commits; deliver them.
    Oban.drain_queue(queue: :events)

    %{rows: [[lifecycle_events, actions]]} =
      SQL.query!(
        Repo,
        """
        SELECT
          coalesce(string_agg(to_jsonb(event)::text, ''), ''),
          coalesce(array_agg(event.unmapped->>'action'), ARRAY[]::text[])
        FROM platform.ocsf_events event
        WHERE event.unmapped->>'network_credential_secret_id' = $1
        """,
        [to_string(secret_id)]
      )

    # Raw bytes: a text search of an encoding of the column could never find
    # the plaintext even if it were stored unencrypted.
    assert is_binary(ciphertext) and byte_size(ciphertext) > 0
    assert :binary.match(ciphertext, marker) == :nomatch
    refute versions =~ marker
    refute versions =~ legacy_password
    refute lifecycle_events =~ marker
    assert "start_rotation" in actions
    assert "complete_rotation" in actions
  end
end
