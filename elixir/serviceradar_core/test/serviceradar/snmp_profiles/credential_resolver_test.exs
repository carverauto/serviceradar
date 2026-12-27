defmodule ServiceRadar.SNMPProfiles.CredentialResolverTest do
  @moduledoc """
  Tests for SNMP credential resolution precedence.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialSecretResolutionAudit
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  describe "resolve_for_device/2" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "uses device override when present" do
      actor = SystemActor.system(:test)
      device_uid = Ecto.UUID.generate()
      hostname = "device-override-test-#{System.unique_integer([:positive])}"

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: hostname,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Override Profile #{System.unique_integer([:positive])}",
            target_query: ~s(in:devices hostname:"#{hostname}"),
            priority: 100,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _override} =
        DeviceSNMPCredential
        |> Ash.Changeset.for_create(
          :create,
          %{
            device_id: device_uid,
            version: :v2c,
            community: "private"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, %{credential: credential, source: :device_override}} =
               CredentialResolver.resolve_for_device(device_uid, actor)

      assert credential.community == "private"
    end

    @tag :integration
    test "falls back to profile credentials when no override exists" do
      actor = SystemActor.system(:test)
      device_uid = Ecto.UUID.generate()
      hostname = "profile-cred-test-#{System.unique_integer([:positive])}"

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: hostname,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Profile Credential #{System.unique_integer([:positive])}",
            target_query: ~s(in:devices hostname:"#{hostname}"),
            priority: 100,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, %{credential: credential, source: :profile}} =
               CredentialResolver.resolve_for_device(device_uid, actor)

      assert credential.community == "public"
    end

    @tag :integration
    test "bound credentials infer security without inheriting the profile no-auth default" do
      actor = SystemActor.system(:test)

      for {payload, record_level, expected_level} <- [
            {%{"auth_password" => "invented-auth-secret", "priv_protocol" => "aes"},
             :no_auth_no_priv, :auth_priv},
            {%{"auth_password" => "invented-auth-secret"}, :no_auth_no_priv, :auth_no_priv},
            {%{}, :no_auth_no_priv, :no_auth_no_priv},
            {%{"security_level" => "noAuthNoPriv", "auth_password" => "unused-secret"},
             :auth_priv, :no_auth_no_priv},
            {%{"auth_password" => "invented-auth-secret", "priv_protocol" => "aes"},
             :auth_no_priv, :auth_no_priv}
          ] do
        {:ok, secret} =
          NetworkCredentialSecret
          |> Ash.Changeset.for_create(
            :create,
            %{
              name: "synthetic-snmp-#{System.unique_integer([:positive])}",
              provider: "snmp",
              credential_kind: :snmp,
              secret_payload:
                Jason.encode!(
                  Map.merge(%{"username" => "test-reader", "auth_protocol" => "sha"}, payload)
                )
            },
            actor: actor
          )
          |> Ash.create(actor: actor)

        credential =
          CredentialResolver.build_credential(
            %{version: :v3, security_level: record_level, credential_secret_id: secret.id},
            actor
          )

        assert %{version: :v3, security_level: ^expected_level} = credential
      end
    end

    @tag :integration
    test "broker payload with an unrecognised security level refuses instead of inferring" do
      actor = SystemActor.system(:test)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "synthetic-snmp-#{System.unique_integer([:positive])}",
            provider: "snmp",
            credential_kind: :snmp,
            secret_payload:
              Jason.encode!(%{
                "username" => "test-reader",
                "auth_protocol" => "sha",
                "security_level" => "super-safe",
                "auth_password" => "invented-auth-secret"
              })
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:error, {:unknown_security_level, "super-safe"}} =
               CredentialResolver.build_credential(
                 %{
                   version: :v3,
                   security_level: :no_auth_no_priv,
                   credential_secret_id: secret.id
                 },
                 actor
               )
    end

    @tag :integration
    test "a bound credential that is not an SNMP credential is refused" do
      actor = SystemActor.system(:test)

      secret =
        Ash.create!(
          NetworkCredentialSecret,
          %{
            name: "example-token-#{System.unique_integer([:positive])}",
            provider: "example-api",
            credential_kind: :api_token,
            secret_payload: "example-token"
          },
          action: :create,
          actor: actor
        )

      assert {:error, :not_an_snmp_credential} =
               CredentialResolver.build_credential(
                 %{version: :v2c, credential_secret_id: secret.id},
                 actor
               )

      assert {:ok, []} = CredentialSecretResolutionAudit.list_for_secret(secret.id, actor: actor)
    end

    @tag :integration
    test "credential rule wins over a profile-bound secret" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      device_uid = Ecto.UUID.generate()
      hostname = "snmp-rule-#{unique}"
      agent_id = "agent-snmp-#{unique}"

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: hostname,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile_secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "profile-snmp-#{unique}",
            provider: "snmp",
            credential_kind: :snmp,
            secret_payload: Jason.encode!(%{"community" => "profile-community"})
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Rule vs profile #{unique}",
            target_query: ~s(in:devices hostname:"#{hostname}"),
            priority: 100,
            version: :v2c,
            credential_secret_id: profile_secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, rule_secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "rule-snmp-#{unique}",
            provider: "snmp",
            credential_kind: :snmp,
            username: "serviceradar",
            secret_payload:
              Jason.encode!(%{
                "username" => "serviceradar",
                "security_level" => "authPriv",
                "auth_protocol" => "sha",
                "auth_password" => "unifi-pass",
                "priv_protocol" => "aes"
              })
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _rule} =
        NetworkCredentialRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "snmp-rule-#{unique}",
            provider: "snmp",
            auth_method: "v3",
            purpose: "snmp_monitoring",
            target_query: "in:devices",
            scope_type: :agent,
            scope_value: agent_id,
            secret_id: rule_secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, %{credential: credential, source: :credential_rule}} =
               CredentialResolver.resolve_for_device(device_uid, actor, agent_id: agent_id)

      assert credential.version == :v3
      assert credential.username == "serviceradar"
      assert credential.security_level == :auth_priv
      assert credential.auth_protocol == :sha
      assert credential.priv_protocol == :aes
      assert credential.auth_password == "unifi-pass"
      assert credential.priv_password == "unifi-pass"
    end

    @tag :integration
    test "device_uid_for_host follows confirmed IP aliases back to the canonical device" do
      actor = SystemActor.system(:test)
      device_uid = "sr:" <> Ecto.UUID.generate()
      hostname = "alias-credential-test-#{System.unique_integer([:positive])}"
      ip_seed = System.unique_integer([:positive])
      public_ip = "198.51.100.#{rem(ip_seed, 200) + 1}"
      alias_ip = "100.64.#{rem(div(ip_seed, 200), 200) + 1}.#{rem(ip_seed, 200) + 1}"

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: hostname,
            ip: public_ip,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _conflicting_device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: Ecto.UUID.generate(),
            hostname: "alias-collision-test-#{System.unique_integer([:positive])}",
            ip: alias_ip,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: device_uid,
            partition: "default",
            alias_type: :ip,
            alias_value: alias_ip,
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _confirmed} =
        DeviceAliasState.record_sighting(
          alias_state,
          %{confirm_threshold: 1},
          actor: actor
        )

      assert {:ok, ^device_uid} = CredentialResolver.device_uid_for_host(alias_ip, actor)
    end

    @tag :integration
    test "device_uid_for_host prefers the device holding the host as its address" do
      actor = SystemActor.system(:test)
      ip_seed = System.unique_integer([:positive])
      host = "203.0.113.#{rem(ip_seed, 250) + 1}"

      # Created first and with the lower uid, so an unordered read reaches it
      # first: a device whose name merely spells the address.
      named_uid = "sr:00000000-0000-4000-8000-#{String.pad_leading("#{ip_seed}", 12, "0")}"
      addressed_uid = "sr:ffffffff-ffff-4fff-bfff-#{String.pad_leading("#{ip_seed}", 12, "0")}"

      for attrs <- [%{uid: named_uid, name: host}, %{uid: addressed_uid, ip: host}] do
        {:ok, _device} =
          Device
          |> Ash.Changeset.for_create(
            :create,
            Map.merge(attrs, %{
              type_id: 10,
              created_time: DateTime.utc_now(),
              modified_time: DateTime.utc_now()
            }),
            actor: actor
          )
          |> Ash.create(actor: actor)
      end

      assert {:ok, ^addressed_uid} = CredentialResolver.device_uid_for_host(host, actor)
    end

    @tag :integration
    test "device_uid_for_host requires a unique live match for hostname and name" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      dup_hostname = "dup-host-#{unique}.example.com"
      dup_name = "dup-name-#{unique}.example.com"
      uniq_hostname = "uniq-host-#{unique}.example.com"
      uniq_name = "uniq-name-#{unique}.example.com"
      uniq_host_uid = "sr:uniq-host-#{unique}"
      uniq_name_uid = "sr:uniq-name-#{unique}"
      now = DateTime.utc_now()

      for attrs <- [
            %{uid: "sr:dup-host-a-#{unique}", hostname: dup_hostname},
            %{uid: "sr:dup-host-b-#{unique}", hostname: dup_hostname},
            %{uid: "sr:dup-host-name-fallthrough-#{unique}", name: dup_hostname},
            %{uid: "sr:dup-name-a-#{unique}", name: dup_name},
            %{uid: "sr:dup-name-b-#{unique}", name: dup_name},
            %{uid: uniq_host_uid, hostname: uniq_hostname},
            %{uid: uniq_name_uid, name: uniq_name}
          ] do
        {:ok, _device} =
          Device
          |> Ash.Changeset.for_create(
            :create,
            Map.merge(attrs, %{
              type_id: 10,
              created_time: now,
              modified_time: now
            }),
            actor: actor
          )
          |> Ash.create(actor: actor)
      end

      assert {:error, :device_not_found} =
               CredentialResolver.device_uid_for_host(dup_hostname, actor)

      assert {:error, :device_not_found} =
               CredentialResolver.device_uid_for_host(dup_name, actor)

      assert {:ok, ^uniq_host_uid} = CredentialResolver.device_uid_for_host(uniq_hostname, actor)
      assert {:ok, ^uniq_name_uid} = CredentialResolver.device_uid_for_host(uniq_name, actor)
    end

    @tag :integration
    test "a failed SRQL targeting read does not fall back to the default profile" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      device_uid = Ecto.UUID.generate()
      hostname = "srql-read-failure-#{unique}"

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: hostname,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _targeted} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Targeted #{unique}",
            target_query: ~s(in:devices hostname:"#{hostname}"),
            priority: 100,
            version: :v2c,
            community: "targeted-community"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, default_profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Default #{unique}",
            version: :v2c,
            community: "default-community"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _default_profile} =
        default_profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      assert {:ok, %{credential: %{community: "targeted-community"}, source: :profile}} =
               CredentialResolver.resolve_for_device(device_uid, actor)

      Repo.query!("ALTER TABLE platform.ocsf_devices RENAME TO _ocsf_devices_hidden")

      try do
        assert {:error, _} = CredentialResolver.resolve_for_device(device_uid, actor)
      after
        Repo.query!("ALTER TABLE platform._ocsf_devices_hidden RENAME TO ocsf_devices")
      end

      assert {:ok, %{credential: %{community: "targeted-community"}, source: :profile}} =
               CredentialResolver.resolve_for_device(device_uid, actor)
    end

    @tag :integration
    test "ownership metadata judges stored overrides and device profiles by which secrets are set" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      complete_uid = Ecto.UUID.generate()
      incomplete_uid = Ecto.UUID.generate()
      profiled_uid = Ecto.UUID.generate()
      hostname = "presence-profiled-#{unique}"

      for {uid, name} <- [
            {complete_uid, "presence-complete-#{unique}"},
            {incomplete_uid, "presence-incomplete-#{unique}"},
            {profiled_uid, hostname}
          ] do
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: uid,
            hostname: name,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end

      for attrs <- [
            %{device_id: complete_uid, version: :v2c, community: "private"},
            %{
              device_id: incomplete_uid,
              version: :v3,
              username: "poller",
              security_level: :auth_priv,
              auth_protocol: :sha,
              auth_password: "auth-secret"
            }
          ] do
        DeviceSNMPCredential
        |> Ash.Changeset.for_create(:create, attrs, actor: actor)
        |> Ash.create!(actor: actor)
      end

      SNMPProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Presence Profile #{unique}",
          target_query: ~s(in:devices hostname:"#{hostname}"),
          priority: 100,
          version: :v3,
          username: "poller",
          security_level: :auth_no_priv,
          auth_protocol: :sha,
          auth_password: "auth-secret"
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      assert {:ok, overrides} =
               CredentialResolver.device_override_completeness(
                 [complete_uid, incomplete_uid, profiled_uid],
                 actor
               )

      assert overrides == %{complete_uid => true, incomplete_uid => false}

      assert {:ok, %{^profiled_uid => :complete}} =
               CredentialResolver.device_profile_states([profiled_uid], actor)
    end

    @tag :integration
    test "an internal secret that stores no payload is not usable for ownership" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])

      create = fn name, attrs ->
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(%{name: name, provider: "snmp", credential_kind: :opaque}, attrs),
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end

      stored = create.("Stored payload #{unique}", %{secret_payload: "stored-community"})
      empty = create.("Empty payload #{unique}", %{})

      assert {:ok, usability} =
               CredentialResolver.secret_usability(
                 [%{credential_secret_id: stored.id}, %{credential_secret_id: empty.id}],
                 actor
               )

      assert usability == %{to_string(stored.id) => :usable, to_string(empty.id) => :unusable}
    end

    @tag :integration
    test "a failed default profile read is an error, not a missing credential" do
      actor = SystemActor.system(:test)

      Repo.query!("ALTER TABLE platform.snmp_profiles RENAME TO _snmp_profiles_hidden")

      try do
        assert {:error, _} = CredentialResolver.resolve_for_device("not-a-uuid", actor)
      after
        Repo.query!("ALTER TABLE platform._snmp_profiles_hidden RENAME TO snmp_profiles")
      end

      assert {:ok, %{source: source}} =
               CredentialResolver.resolve_for_device("not-a-uuid", actor)

      assert source in [:none, :default_profile, :credential_rule]
    end

    @tag :integration
    test "a failed credential rule match read does not fall through to no credential" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      device_uid = Ecto.UUID.generate()
      hostname = "rule-read-failure-#{unique}"
      agent_id = "agent-rule-read-#{unique}"

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: hostname,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "rule-read-#{unique}",
            provider: "snmp",
            credential_kind: :opaque,
            secret_payload: "rule-community"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _rule} =
        NetworkCredentialRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "rule-read-#{unique}",
            provider: "snmp",
            auth_method: :community,
            purpose: "snmp_monitoring",
            target_query: ~s(in:devices hostname:"#{hostname}"),
            scope_type: :agent,
            scope_value: agent_id,
            secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, %{credential: %{community: "rule-community"}, source: :credential_rule}} =
               CredentialResolver.resolve_for_device(device_uid, actor, agent_id: agent_id)

      Repo.query!("ALTER TABLE platform.ocsf_devices RENAME TO _ocsf_devices_hidden")

      try do
        assert {:error, _} =
                 CredentialResolver.resolve_for_device(device_uid, actor, agent_id: agent_id)
      after
        Repo.query!("ALTER TABLE platform._ocsf_devices_hidden RENAME TO ocsf_devices")
      end

      assert {:ok, %{credential: %{community: "rule-community"}, source: :credential_rule}} =
               CredentialResolver.resolve_for_device(device_uid, actor, agent_id: agent_id)
    end
  end

  describe "credential_complete?/1 and record_credential_state/2" do
    test "validates v2c and v3 completeness and fails closed on unknown security level" do
      assert CredentialResolver.credential_complete?(%{community: "public"})
      refute CredentialResolver.credential_complete?(%{version: :v2c, community: ""})
      refute CredentialResolver.credential_complete?(nil)

      assert CredentialResolver.credential_complete?(%{
               version: :v3,
               username: "poller",
               security_level: :no_auth_no_priv
             })

      assert CredentialResolver.credential_complete?(%{
               version: :v3,
               username: "poller",
               security_level: :auth_no_priv,
               auth_password: "auth-secret"
             })

      refute CredentialResolver.credential_complete?(%{
               version: :v3,
               username: "poller",
               security_level: :auth_priv,
               auth_password: "auth-secret"
             })

      assert CredentialResolver.credential_complete?(%{
               version: :v3,
               username: "poller",
               security_level: :auth_priv,
               auth_password: "auth-secret",
               priv_password: "priv-secret"
             })

      refute CredentialResolver.credential_complete?(%{
               version: :v3,
               username: "poller",
               security_level: :unknown_level
             })
    end

    test "a missing record references no secret" do
      assert {:ok, %{}} = CredentialResolver.secret_usability([nil], SystemActor.system(:test))
      assert CredentialResolver.record_credential_state(nil, %{}) == :absent
    end

    test "marks unusable or unclassified reusable credentials as :partial so fallback stops without claiming ownership" do
      record = %{credential_secret_id: "sec-1"}

      assert CredentialResolver.record_credential_state(record, %{"sec-1" => :usable}) ==
               :complete

      assert CredentialResolver.record_credential_state(record, %{"sec-1" => :unusable}) ==
               :partial

      refute CredentialResolver.record_credential_complete?(record, %{"sec-1" => :unusable})
      assert CredentialResolver.record_credential_state(record, %{}) == :partial
      refute CredentialResolver.record_credential_complete?(record, %{})
    end
  end
end
