defmodule ServiceRadar.Credentials.CredentialDestinationAuthorizationTest do
  @moduledoc """
  Database-free tests for credential destination authorization, kind predicates,
  and pre-broker SNMP kind enforcement.
  """

  use ExUnit.Case, async: true

  alias Ash.Changeset.OriginalDataNotAvailable
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.Validations.AwxCredential
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.Validations.CredentialDestinationAuthorized
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController
  alias ServiceRadar.NetworkDiscovery.Validations.ControllerCredential
  alias ServiceRadar.NetworkDiscovery.Validations.SeedAuthorized
  alias ServiceRadar.NetworkDiscovery.Validations.SNMPCredential
  alias ServiceRadar.SNMPProfiles.CredentialResolver

  @system SystemActor.system(:credential_destination_unit_test)
  @admin %{id: "00000000-0000-4000-8000-000000000001", role: :admin}
  @operator %{id: "00000000-0000-4000-8000-000000000002", role: :operator}
  @delegated_operator %{
    id: "00000000-0000-4000-8000-000000000003",
    role: :operator,
    permissions: MapSet.new(["settings.credentials.manage"])
  }
  @network_only_actor %{
    id: "00000000-0000-4000-8000-000000000004",
    role: :operator,
    permissions: MapSet.new(["settings.networks.manage"])
  }
  @secret_id "00000000-0000-4000-8000-000000000010"
  @other_secret_id "00000000-0000-4000-8000-000000000011"
  @job_id "00000000-0000-4000-8000-000000000020"

  describe "CredentialDestinationAuthorized actor permissions and atomic fallback" do
    test "permits system actors, admins, and actors with settings.credentials.manage, and refuses others" do
      assert CredentialDestinationAuthorized.permitted?(@system)
      assert CredentialDestinationAuthorized.permitted?(@admin)
      assert CredentialDestinationAuthorized.permitted?(@delegated_operator)

      refute CredentialDestinationAuthorized.permitted?(@operator)
      refute CredentialDestinationAuthorized.permitted?(@network_only_actor)
      refute CredentialDestinationAuthorized.permitted?(nil)
    end

    test "atomic/3 requires loaded data for unauthorized or missing actors" do
      changeset = %Ash.Changeset{data: %OriginalDataNotAvailable{}}
      opts = [reference: :credential_secret_id, destination: [:base_url]]

      assert :ok == CredentialDestinationAuthorized.atomic(changeset, opts, %{actor: @system})
      assert :ok == CredentialDestinationAuthorized.atomic(changeset, opts, %{actor: @admin})

      for actor <- [@operator, @network_only_actor, nil] do
        assert {:not_atomic, _} =
                 CredentialDestinationAuthorized.atomic(changeset, opts, %{actor: actor})
      end
    end

    test "SeedAuthorized.atomic/3 requires loaded data for unauthorized or missing actors" do
      changeset = %Ash.Changeset{data: %OriginalDataNotAvailable{}}

      assert :ok == SeedAuthorized.atomic(changeset, [], %{actor: @system})
      assert :ok == SeedAuthorized.atomic(changeset, [], %{actor: @admin})

      for actor <- [@operator, nil] do
        assert {:not_atomic, _} = SeedAuthorized.atomic(changeset, [], %{actor: actor})
      end
    end

    test "SeedAuthorized.validate/3 allows permitted actors and unchanged seed edits" do
      seed = %MapperSeed{id: Ash.UUID.generate(), mapper_job_id: @job_id, seed: "192.0.2.10"}
      unchanged = Ash.Changeset.for_update(seed, :update, %{seed: "192.0.2.10"}, actor: @operator)
      assert unchanged.valid?

      changed = Ash.Changeset.for_update(seed, :update, %{seed: "192.0.2.11"}, actor: @admin)
      assert changed.valid?
    end
  end

  describe "mapper controller destination authorization" do
    test "refuses base_url and insecure_skip_verify moves for operators and nil actors when a secret is stored" do
      for {resource, stored_attrs} <- [
            {MapperUnifiController, %{credential_secret_id: @secret_id}},
            {MapperUnifiController, %{encrypted_api_key: <<"stored-ciphertext">>}},
            {MapperMikrotikController, %{credential_secret_id: @secret_id, username: "example"}},
            {MapperMikrotikController,
             %{encrypted_password: <<"stored-ciphertext">>, username: "example"}}
          ] do
        record = controller_record(resource, stored_attrs)

        for {field, value} <- [
              {:base_url, "https://198.51.100.20"},
              {:insecure_skip_verify, true}
            ] do
          for actor <- [@operator, @network_only_actor, nil] do
            changeset = Ash.Changeset.for_update(record, :update, %{field => value}, actor: actor)
            refute changeset.valid?
            assert_refusal(changeset, field)
          end

          for actor <- [@admin, @delegated_operator, @system] do
            changeset = Ash.Changeset.for_update(record, :update, %{field => value}, actor: actor)
            assert changeset.valid?
          end
        end
      end
    end

    test "allows non-destination edits and inline-secret replacement when no reference remains" do
      unifi = controller_record(MapperUnifiController, %{credential_secret_id: @secret_id})

      renamed =
        Ash.Changeset.for_update(
          unifi,
          :update,
          %{
            name: "Renamed",
            base_url: unifi.base_url,
            insecure_skip_verify: unifi.insecure_skip_verify,
            credential_secret_id: @secret_id
          },
          actor: @operator
        )

      assert renamed.valid?

      inline_mikrotik =
        controller_record(MapperMikrotikController, %{
          username: "example",
          encrypted_password: <<"stored-ciphertext">>
        })

      replaced =
        Ash.Changeset.for_update(
          inline_mikrotik,
          :update,
          %{base_url: "https://198.51.100.30/rest", password: "example-new-password"},
          actor: @operator
        )

      assert replaced.valid?

      blank_replacement =
        Ash.Changeset.for_update(
          inline_mikrotik,
          :update,
          %{base_url: "https://198.51.100.30/rest", password: ""},
          actor: @operator
        )

      refute blank_replacement.valid?
      assert_refusal(blank_replacement, :base_url)

      bound_mikrotik =
        controller_record(MapperMikrotikController, %{
          username: "example",
          credential_secret_id: @secret_id
        })

      inline_with_bound_ref =
        Ash.Changeset.for_update(
          bound_mikrotik,
          :update,
          %{base_url: "https://198.51.100.30/rest", password: "example-new-password"},
          actor: @operator
        )

      refute inline_with_bound_ref.valid?
      assert_refusal(inline_with_bound_ref, :base_url)

      both_stored =
        controller_record(MapperMikrotikController, %{
          username: "example",
          credential_secret_id: @secret_id,
          encrypted_password: <<"stored-ciphertext">>
        })

      cleared_ref_kept_inline =
        Ash.Changeset.for_update(
          both_stored,
          :update,
          %{credential_secret_id: nil, base_url: "https://198.51.100.30/rest"},
          actor: @operator
        )

      refute cleared_ref_kept_inline.valid?
      assert_refusal(cleared_ref_kept_inline, :base_url)

      cleared_ref_replaced_inline =
        Ash.Changeset.for_update(
          both_stored,
          :update,
          %{
            credential_secret_id: nil,
            base_url: "https://198.51.100.30/rest",
            password: "example-new-password"
          },
          actor: @operator
        )

      assert cleared_ref_replaced_inline.valid?
    end

    test "allows operator to create a controller with an inline secret and refuses setting a reference" do
      inline_create =
        Ash.Changeset.for_create(
          MapperMikrotikController,
          :create,
          %{
            mapper_job_id: @job_id,
            base_url: "https://192.0.2.40/rest",
            username: "example",
            password: "example-password"
          },
          actor: @operator
        )

      assert inline_create.valid?

      opts = [
        reference: :credential_secret_id,
        destination: [:base_url, :insecure_skip_verify],
        inline_secret: :password
      ]

      ref_changeset =
        MapperMikrotikController
        |> Ash.Changeset.new()
        |> Ash.Changeset.change_attribute(:credential_secret_id, @secret_id)

      for actor <- [@operator, nil] do
        assert {:error, error} =
                 CredentialDestinationAuthorized.validate(ref_changeset, opts, %{actor: actor})

        assert error[:field] == :credential_secret_id
        assert error[:message] =~ "needs permission to manage credentials"
      end

      for actor <- [@admin, @system] do
        assert :ok ==
                 CredentialDestinationAuthorized.validate(ref_changeset, opts, %{actor: actor})
      end
    end
  end

  describe "discovery job and device SNMP credential destination authorization" do
    test "enforces discovery_mode and seed_query rules on bound and unbound mapper jobs" do
      bound_job = %MapperJob{
        id: @job_id,
        name: "Example bound job",
        discovery_mode: :api,
        options: %{"seed_query" => "in:devices hostname:edge.example.com"},
        snmp_credential_secret_id: @secret_id
      }

      for actor <- [@operator, nil] do
        mode_change =
          Ash.Changeset.for_update(bound_job, :update, %{discovery_mode: :snmp}, actor: actor)

        refute mode_change.valid?
        assert_refusal(mode_change, :discovery_mode)
      end

      for actor <- [@admin, @system] do
        mode_change =
          Ash.Changeset.for_update(bound_job, :update, %{discovery_mode: :snmp}, actor: actor)

        assert mode_change.valid?
      end

      unrelated =
        Ash.Changeset.for_update(
          bound_job,
          :update,
          %{description: "Updated note", discovery_mode: :api},
          actor: @operator
        )

      assert unrelated.valid?

      cleared_and_moved =
        Ash.Changeset.for_update(
          bound_job,
          :update,
          %{snmp_credential_secret_id: nil, discovery_mode: :snmp},
          actor: @operator
        )

      assert cleared_and_moved.valid?

      unbound_job = %{bound_job | snmp_credential_secret_id: nil, options: %{}}

      unbound_moved =
        Ash.Changeset.for_update(unbound_job, :update, %{discovery_mode: :snmp}, actor: @operator)

      assert unbound_moved.valid?

      job_opts = [
        reference: :snmp_credential_secret_id,
        destination: [:discovery_mode, options: {MapperTargets, :query}]
      ]

      changed_query =
        bound_job
        |> Ash.Changeset.new()
        |> Ash.Changeset.change_attribute(:options, %{
          "seed_query" => "in:devices hostname:other.example.com"
        })

      assert {:error, error} =
               CredentialDestinationAuthorized.validate(changed_query, job_opts, %{
                 actor: @operator
               })

      assert error[:field] == :options
      assert error[:message] =~ "needs permission to manage credentials"

      same_query_new_option =
        bound_job
        |> Ash.Changeset.new()
        |> Ash.Changeset.change_attribute(:options, %{
          "seed_query" => "in:devices hostname:edge.example.com",
          "recursive" => "false"
        })

      assert :ok ==
               CredentialDestinationAuthorized.validate(same_query_new_option, job_opts, %{
                 actor: @operator
               })
    end

    test "allows operator inline device SNMP credential and refuses binding a stored reference" do
      for action <- [:create, :upsert] do
        changeset =
          Ash.Changeset.for_create(
            DeviceSNMPCredential,
            action,
            %{device_id: "sr:device-1", version: :v2c},
            actor: @operator
          )

        assert changeset.valid?
      end

      opts = [reference: :credential_secret_id]

      inline_changeset =
        DeviceSNMPCredential
        |> Ash.Changeset.new()
        |> Ash.Changeset.set_argument(:community, "example-community")

      assert :ok ==
               CredentialDestinationAuthorized.validate(inline_changeset, opts, %{
                 actor: @operator
               })

      bind_changeset =
        DeviceSNMPCredential
        |> Ash.Changeset.new()
        |> Ash.Changeset.change_attribute(:credential_secret_id, @other_secret_id)

      for actor <- [@operator, nil] do
        assert {:error, error} =
                 CredentialDestinationAuthorized.validate(bind_changeset, opts, %{actor: actor})

        assert error[:field] == :credential_secret_id
        assert error[:message] =~ "needs permission to manage credentials"
      end

      assert :ok ==
               CredentialDestinationAuthorized.validate(bind_changeset, opts, %{actor: @admin})

      clear_changeset =
        %DeviceSNMPCredential{device_id: "sr:device-1", credential_secret_id: @secret_id}
        |> Ash.Changeset.new()
        |> Ash.Changeset.change_attribute(:credential_secret_id, nil)

      assert :ok ==
               CredentialDestinationAuthorized.validate(clear_changeset, opts, %{actor: @operator})
    end
  end

  describe "kind predicates and CredentialResolver pre-broker guard" do
    test "each provider's predicate classifies usable secret kinds accurately" do
      assert SNMPCredential.snmp_credential?(%{provider: "snmp", credential_kind: :snmp})
      assert SNMPCredential.snmp_credential?(%{provider: "custom", credential_kind: :snmp})
      assert SNMPCredential.snmp_credential?(%{provider: "snmp", credential_kind: :opaque})
      refute SNMPCredential.snmp_credential?(%{provider: "awx", credential_kind: :api_token})
      refute SNMPCredential.snmp_credential?(%{provider: "unifi", credential_kind: :api_token})
      refute SNMPCredential.snmp_credential?(nil)

      assert ControllerCredential.usable?(:unifi, %{
               provider: "unifi",
               credential_kind: :api_token
             })

      assert ControllerCredential.usable?(:unifi, %{provider: "unifi", credential_kind: :opaque})

      refute ControllerCredential.usable?(:unifi, %{
               provider: "unifi",
               credential_kind: :username_password
             })

      refute ControllerCredential.usable?(:unifi, %{
               provider: "mikrotik",
               credential_kind: :opaque
             })

      refute ControllerCredential.usable?(:unifi, nil)

      assert ControllerCredential.usable?(:mikrotik, %{
               provider: "mikrotik",
               credential_kind: :username_password
             })

      assert ControllerCredential.usable?(:mikrotik, %{
               provider: "mikrotik",
               credential_kind: :opaque
             })

      refute ControllerCredential.usable?(:mikrotik, %{
               provider: "mikrotik",
               credential_kind: :api_token
             })

      refute ControllerCredential.usable?(:mikrotik, %{
               provider: "unifi",
               credential_kind: :opaque
             })

      refute ControllerCredential.usable?(:mikrotik, nil)

      assert AwxCredential.usable?(%{provider: "awx", credential_kind: :api_token})
      assert AwxCredential.usable?(%{provider: "awx", credential_kind: :opaque})
      refute AwxCredential.usable?(%{provider: "awx", credential_kind: :username_password})
      refute AwxCredential.usable?(%{provider: "unifi", credential_kind: :api_token})
      refute AwxCredential.usable?(nil)
    end

    test "CredentialResolver refuses non-SNMP internal and external secrets before broker resolution or auditing" do
      test_pid = self()

      audit_sink = fn attrs ->
        send(test_pid, {:unexpected_audit, attrs})
        :ok
      end

      for {source_type, provider, kind} <- [
            {:internal_encrypted, "awx", :api_token},
            {:external_reference, "proxmox", :api_token},
            {:internal_encrypted, "s3", :username_password}
          ] do
        secret = %NetworkCredentialSecret{
          id: @secret_id,
          name: "non-snmp-#{provider}",
          provider: provider,
          credential_kind: kind,
          source_type: source_type,
          encrypted_secret_payload: <<"unreadable-ciphertext-if-decrypted">>
        }

        assert {:error, :not_an_snmp_credential} =
                 CredentialResolver.build_credential(
                   %{version: :v2c, credential_secret_id: @secret_id},
                   @system,
                   loaded_secrets: %{@secret_id => {:ok, secret}},
                   audit_sink: audit_sink
                 )

        refute_received {:unexpected_audit, _}
      end
    end
  end

  defp controller_record(MapperUnifiController, extra) do
    struct!(
      MapperUnifiController,
      Map.merge(
        %{
          id: Ash.UUID.generate(),
          mapper_job_id: @job_id,
          name: "Example UniFi",
          base_url: "https://192.0.2.10/proxy/network/integration/v1",
          insecure_skip_verify: false,
          credential_secret_id: nil,
          encrypted_api_key: nil
        },
        extra
      )
    )
  end

  defp controller_record(MapperMikrotikController, extra) do
    struct!(
      MapperMikrotikController,
      Map.merge(
        %{
          id: Ash.UUID.generate(),
          mapper_job_id: @job_id,
          name: "Example MikroTik",
          base_url: "https://192.0.2.10/rest",
          username: "example",
          insecure_skip_verify: false,
          credential_secret_id: nil,
          encrypted_password: nil
        },
        extra
      )
    )
  end

  defp assert_refusal(changeset, field) do
    assert Enum.any?(changeset.errors, fn error ->
             Map.get(error, :field) == field and
               String.contains?(to_string(Map.get(error, :message, "")), "needs permission")
           end)
  end
end
