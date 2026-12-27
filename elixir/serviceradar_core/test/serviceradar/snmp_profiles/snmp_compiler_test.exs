defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerTest do
  @moduledoc """
  Tests for the SNMPCompiler module.

  Tests config compilation, validation, profile resolution, and credential handling.
  """

  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.ConfigInvalidator
  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.AgentConfig.DependencyDispatcher
  alias ServiceRadar.AgentConfig.DependencyResolvers
  alias ServiceRadar.Credentials.CredentialSecretProvider
  alias ServiceRadar.Credentials.CredentialSecretResolutionAudit
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Edge.PipelineSetting
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  require Ash.Query

  defmodule ScopeConfigServer do
    @moduledoc false
    def invalidate(type, agents) do
      send(self(), {:scoped_invalidation, type, agents})
      :ok
    end
  end

  defmodule ScopeDiagnostics do
    @moduledoc false
    def record(_diagnostic), do: :ok
  end

  defp clear_scope_profiles(actor) do
    for profile <- Ash.read!(SNMPProfile, actor: actor) do
      profile =
        if profile.is_default do
          profile
          |> Ash.Changeset.for_update(:unset_default, %{}, actor: actor)
          |> Ash.update!(actor: actor)
        else
          profile
        end

      Ash.destroy!(profile, actor: actor)
    end
  end

  defp scope_profile(actor, name, agents, query) do
    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Synthetic #{name}",
        enabled: true,
        agent_ids: agents,
        target_query: query
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  describe "module structure" do
    test "module is loaded and defined" do
      assert Code.ensure_loaded?(SNMPCompiler)
    end

    test "implements Compiler behaviour" do
      behaviours = SNMPCompiler.__info__(:attributes)[:behaviour] || []
      assert ServiceRadar.AgentConfig.Compiler in behaviours
    end

    test "config_type returns :snmp" do
      assert SNMPCompiler.config_type() == :snmp
    end

    test "source_resources returns expected modules" do
      resources = SNMPCompiler.source_resources()
      assert SNMPProfile in resources
      assert SNMPTarget in resources
      assert SNMPOIDConfig in resources
    end
  end

  describe "disabled_config/0" do
    test "returns disabled config structure" do
      config = SNMPCompiler.disabled_config()

      assert config["enabled"] == false
      assert config["profile_id"] == nil
      assert config["profile_name"] == nil
      assert config["targets"] == []
    end
  end

  describe "shared_oids_document/1 (#6031)" do
    test "deduplicates repeated per-target OID lists into sorted oid_sets and rehydrates exactly" do
      shared_oids = [
        %{
          "oid" => ".1.3.6.1.2.1.1.3.0",
          "name" => "sysUpTime",
          "data_type" => "timeticks",
          "scale" => 1.0,
          "delta" => false
        },
        %{
          "oid" => ".1.3.6.1.2.1.31.1.1.1.6",
          "name" => "ifHCInOctets",
          "data_type" => "counter",
          "scale" => 1.0,
          "delta" => true,
          "mode" => "walk",
          "max_rows" => 120,
          "walk_timeout_seconds" => 15
        }
      ]

      other_oids = [
        %{
          "oid" => ".1.3.6.1.2.1.1.5.0",
          "name" => "sysName",
          "data_type" => "string",
          "scale" => 1.0,
          "delta" => false
        }
      ]

      legacy_base = %{
        "enabled" => true,
        "profile_id" => "prof-snmp-1",
        "profile_name" => "Core SNMP",
        "targets" => [
          %{
            "id" => "sr:dev-0001",
            "name" => "switch-01",
            "host" => "192.0.2.10",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => shared_oids
          },
          %{
            "id" => "sr:dev-0002",
            "name" => "switch-02",
            "host" => "192.0.2.11",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => shared_oids
          },
          %{
            "id" => "sr:dev-0003",
            "name" => "router-01",
            "host" => "192.0.2.12",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => other_oids
          }
        ]
      }

      legacy = Map.put(legacy_base, "config_hash", SNMPCompiler.config_hash(legacy_base))
      shared = SNMPCompiler.shared_oids_document(legacy)

      assert shared["format"] == "shared-oids/v1"
      assert length(shared["oid_sets"]) == 2

      assert Enum.map(shared["oid_sets"], & &1["key"]) ==
               Enum.sort(Enum.map(shared["oid_sets"], & &1["key"]))

      assert shared["config_hash"] == SNMPCompiler.config_hash(shared)
      assert shared["config_hash"] != legacy["config_hash"]

      for target <- shared["targets"] do
        refute Map.has_key?(target, "oids")
        assert String.starts_with?(target["oid_set"], "oids-")
      end

      [t1, t2, t3] = shared["targets"]
      assert t1["oid_set"] == t2["oid_set"]
      assert t1["oid_set"] != t3["oid_set"]

      # Rehydrate shared targets and verify exact equality with legacy targets.
      sets_by_key = Map.new(shared["oid_sets"], &{&1["key"], &1["oids"]})

      rehydrated_targets =
        Enum.map(shared["targets"], fn target ->
          oids = Map.fetch!(sets_by_key, target["oid_set"])
          target |> Map.delete("oid_set") |> Map.put("oids", oids)
        end)

      assert rehydrated_targets == legacy["targets"]
    end
  end

  describe "validate/1" do
    test "valid disabled config passes validation" do
      config = SNMPCompiler.disabled_config()
      assert :ok = SNMPCompiler.validate(config)
    end

    test "valid enabled config passes validation" do
      config = %{
        "enabled" => true,
        "targets" => []
      }

      assert :ok = SNMPCompiler.validate(config)
    end

    test "config missing enabled key fails" do
      config = %{"targets" => []}
      assert {:error, "Config missing 'enabled' key"} = SNMPCompiler.validate(config)
    end

    test "enabled config missing targets key fails" do
      config = %{"enabled" => true}
      assert {:error, "Config missing 'targets' key"} = SNMPCompiler.validate(config)
    end
  end

  describe "duplicate_polling_warning/3" do
    test "surfaces unsharded overlap when agent_id is omitted and stays quiet when sharded" do
      profile = %{id: "profile-1", name: "Default SNMP", agent_ids: ["agent-a", "agent-b"]}
      config = %{"targets" => [%{"id" => "sr:router-1"}, %{"id" => "sr:router-2"}]}

      warning = SNMPCompiler.duplicate_polling_warning(profile, config)
      assert warning.profile_id == "profile-1"
      assert warning.agent_scope == :pinned_agents
      assert warning.agent_uids == ["agent-a", "agent-b"]
      assert warning.target_count == 2
      refute Map.has_key?(warning, :target_uids)

      assert nil == SNMPCompiler.duplicate_polling_warning(profile, config, agent_id: "agent-a")
    end

    test "does not infer duplicate polling from an all-agent profile alone" do
      assert nil ==
               SNMPCompiler.duplicate_polling_warning(
                 %{id: "profile-all", agent_ids: []},
                 %{"targets" => [%{"id" => "sr:router-1"}]}
               )
    end

    test "does not warn for a single assigned agent" do
      assert nil ==
               SNMPCompiler.duplicate_polling_warning(
                 %{agent_ids: ["agent-a"]},
                 %{"targets" => [%{"id" => "sr:router-1"}]}
               )
    end
  end

  describe "target_owner_agent/3" do
    test "prefers affinity agent when eligible and falls back to HRW otherwise" do
      pool = ["agent-a", "agent-b", "agent-c"]

      assert "agent-b" == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-b", pool)

      fallback_with_outside =
        SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-outside", pool)

      fallback_without = SNMPCompiler.target_owner_agent("uid:sr:rtr-1", nil, pool)

      assert fallback_with_outside in pool
      assert fallback_with_outside == fallback_without
    end

    test "partitions deterministically independent of pool ordering and handles empty/single pools" do
      assert nil == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-a", nil)
      assert nil == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-a", [])
      assert "agent-only" == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", nil, ["agent-only"])

      forward = ["agent-a", "agent-b", "agent-c"]
      reversed = Enum.reverse(forward)

      for i <- 1..20 do
        key = "uid:sr:switch-#{i}"

        assert SNMPCompiler.target_owner_agent(key, nil, forward) ==
                 SNMPCompiler.target_owner_agent(key, nil, reversed)
      end
    end
  end

  describe "compile/3" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "device invalidation includes reporter, explicit target pollers and every query poller" do
      actor = SystemActor.system(:test)
      uid = "sr:scope-device-#{System.unique_integer([:positive])}"

      clear_scope_profiles(actor)

      device =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: uid,
            ip: "192.0.2.17",
            hostname: "host01.example.com",
            agent_id: "agent-reporter",
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      explicit = scope_profile(actor, "explicit", ["agent-poller-01", "agent-poller-02"], nil)

      query_profile =
        scope_profile(
          actor,
          "query",
          ["agent-query-01", "agent-query-02"],
          "in:devices uid:\"#{uid}\""
        )

      _unrelated =
        scope_profile(actor, "unrelated", ["agent-unrelated"], "in:devices uid:missing-device")

      target =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SyntheticTarget",
            host: device.ip,
            snmp_profile_id: explicit.id,
            version: :v2c
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      oid =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ifInOctets",
            oid: ".1.3.6.1.2.1.2.2.1.10.1",
            snmp_target_id: target.id
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      expected = ~w(agent-reporter agent-poller-01 agent-poller-02 agent-query-01 agent-query-02)
      assert Enum.sort(SNMPCompiler.affected_agents_for_device(uid)) == Enum.sort(expected)
      assert DependencyResolvers.snmp_target_agents(target) == explicit.agent_ids
      assert DependencyResolvers.snmp_oid_agents(oid) == explicit.agent_ids

      notification = %Ash.Notifier.Notification{
        resource: SNMPOIDConfig,
        action: %{type: :update, name: :update},
        data: oid
      }

      assert {:ok, [diagnostic]} =
               DependencyDispatcher.dispatch(notification,
                 config_server: ScopeConfigServer,
                 diagnostics: ScopeDiagnostics
               )

      assert_received {:scoped_invalidation, :snmp, ["agent-poller-01", "agent-poller-02"]}
      assert diagnostic.affected_agents == explicit.agent_ids

      Ash.destroy!(target, actor: actor)

      destroyed_notification = %{
        notification
        | action: %{type: :destroy, name: :destroy},
          changeset:
            Ash.Changeset.set_context(Ash.Changeset.new(oid), %{
              snmp_config_profile_id: explicit.id
            })
      }

      assert {:ok, [_]} =
               DependencyDispatcher.dispatch(destroyed_notification,
                 config_server: ScopeConfigServer,
                 diagnostics: ScopeDiagnostics
               )

      assert_received {:scoped_invalidation, :snmp, ["agent-poller-01", "agent-poller-02"]}

      query_profile
      |> Ash.Changeset.for_update(:update, %{agent_ids: []}, actor: actor)
      |> Ash.update!(actor: actor)

      assert SNMPCompiler.affected_agents_for_device(uid) == :all_online
      assert SNMPCompiler.affected_agents_for_device("missing-device") == :all_online
    end

    @tag :integration
    test "device invalidation includes pollers of an explicit target naming the device in another case" do
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      clear_scope_profiles(actor)
      uid = "sr:scope-case-#{unique}"

      device =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: uid,
            ip: "192.0.2.18",
            hostname: "Scope-Case-#{unique}.Example.COM",
            agent_id: "agent-case-reporter-#{unique}",
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      pollers = ["agent-case-poller-a-#{unique}", "agent-case-poller-b-#{unique}"]
      explicit = scope_profile(actor, "case explicit #{unique}", pollers, nil)

      SNMPTarget
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "SyntheticCaseTarget",
          host: String.downcase(device.hostname),
          snmp_profile_id: explicit.id,
          version: :v2c
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      affected = SNMPCompiler.affected_agents_for_device(uid)

      assert is_list(affected)
      assert Enum.all?(pollers, &(&1 in affected))

      named_uid = "sr:scope-name-#{unique}"

      named =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: named_uid,
            ip: "192.0.2.19",
            name: "Scope-Name-#{unique}",
            agent_id: "agent-name-reporter-#{unique}",
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      name_pollers = ["agent-name-poller-a-#{unique}", "agent-name-poller-b-#{unique}"]
      name_explicit = scope_profile(actor, "name explicit #{unique}", name_pollers, nil)

      SNMPTarget
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "SyntheticCaseNameTarget",
          host: String.downcase(named.name),
          snmp_profile_id: name_explicit.id,
          version: :v2c
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      name_affected = SNMPCompiler.affected_agents_for_device(named_uid)

      assert is_list(name_affected)
      assert Enum.all?(name_pollers, &(&1 in name_affected))
    end

    @tag :integration
    test "returns disabled config when no profile exists" do
      actor = SystemActor.system(:test)

      SNMPProfile
      |> Ash.read!(actor: actor)
      |> Enum.each(fn profile ->
        profile =
          if profile.is_default do
            profile
            |> Ash.Changeset.for_update(:unset_default, %{}, actor: actor)
            |> Ash.update!(actor: actor)
          else
            profile
          end

        Ash.destroy!(profile, actor: actor)
      end)

      assert [] = Ash.read!(SNMPProfile, actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, [])

      assert config["enabled"] == false
      assert config["profile_id"] == nil
      assert config["profile_name"] == nil
      assert config["targets"] == []
    end

    @tag :integration
    test "returns profile config when default profile exists" do
      actor = SystemActor.system(:test)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Compiler Default Profile #{System.unique_integer([:positive])}",
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, [])

      assert config["profile_id"] == profile.id
      assert config["profile_name"] == profile.name
      assert is_list(config["targets"])
    end

    @tag :integration
    test "returns profile with targets and OIDs" do
      # Schema determined by DB connection
      actor = SystemActor.system(:test)

      # Create a profile
      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Network Monitoring #{System.unique_integer([:positive])}",
            poll_interval: 30,
            timeout: 10,
            retries: 2,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      expected_profile_name = profile.name

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      # Create a target with v2c community
      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Core Router #{System.unique_integer([:positive])}",
            host: "192.168.1.1",
            port: 161,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      # Sanitized, not verbatim: the device name contains spaces and the agent
      # admits only [A-Za-z0-9_-] in a target name.
      expected_target_name = String.replace(target.name, ~r/[^A-Za-z0-9_-]/, "_")

      # Create an OID config
      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.2.2.1.10",
            name: "ifInOctets",
            data_type: :counter,
            scale: 1.0,
            delta: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, [])

      assert config["enabled"] == true
      assert config["profile_name"] == expected_profile_name
      assert length(config["targets"]) == 1

      [compiled_target] = config["targets"]
      assert compiled_target["name"] == expected_target_name
      assert compiled_target["host"] == "192.168.1.1"
      assert compiled_target["port"] == 161
      assert compiled_target["version"] == "v2c"
      assert compiled_target["community"] == "public"
      assert compiled_target["poll_interval_seconds"] == 30
      assert compiled_target["timeout_seconds"] == 10
      assert compiled_target["retries"] == 2

      assert length(compiled_target["oids"]) == 1
      [compiled_oid] = compiled_target["oids"]
      assert compiled_oid["oid"] == ".1.3.6.1.2.1.2.2.1.10"
      assert compiled_oid["name"] == "ifInOctets"
      assert compiled_oid["data_type"] == "counter"
      assert compiled_oid["delta"] == true
      refute Map.has_key?(compiled_oid, "mode")
    end

    @tag :integration
    test "compiles a walked OID with row and timeout bounds" do
      actor = SystemActor.system(:test)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Walk Profile #{System.unique_integer([:positive])}",
            poll_interval: 30,
            timeout: 10,
            retries: 2,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Walk Router #{System.unique_integer([:positive])}",
            host: "192.168.2.254",
            port: 161,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.31.1.1.1.6",
            name: "ifHCInOctets",
            data_type: :counter,
            scale: 1.0,
            delta: true,
            mode: :walk,
            max_rows: 200,
            walk_timeout_seconds: 15
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, [])
      [compiled_target] = config["targets"]

      walk_oid =
        Enum.find(compiled_target["oids"], fn oid -> oid["name"] == "ifHCInOctets" end)

      assert walk_oid["mode"] == "walk"
      assert walk_oid["max_rows"] == 200
      assert walk_oid["walk_timeout_seconds"] == 15
      assert walk_oid["oid"] == ".1.3.6.1.2.1.31.1.1.1.6"
    end

    @tag :integration
    test "returns SNMPv3 target with decrypted credentials" do
      # Schema determined by DB connection
      actor = SystemActor.system(:test)

      # Create a profile
      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Secure Monitoring #{System.unique_integer([:positive])}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      # Create a SNMPv3 target
      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Secure Router",
            host: "10.0.0.1",
            port: 161,
            version: :v3,
            username: "snmpuser",
            security_level: :auth_priv,
            auth_protocol: :sha256,
            auth_password: "authpass123",
            priv_protocol: :aes256,
            priv_password: "privpass456"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string,
            snmp_target_id: target.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)

      assert config["enabled"] == true
      assert length(config["targets"]) == 1

      [compiled_target] = config["targets"]
      # "Secure Router" sanitized - a space is not a valid target-name character.
      assert compiled_target["name"] == "Secure_Router"
      assert compiled_target["version"] == "v3"

      v3_auth = compiled_target["v3_auth"]
      assert v3_auth["username"] == "snmpuser"
      assert v3_auth["security_level"] == "authPriv"
      assert v3_auth["auth_protocol"] == "SHA-256"
      # Passwords are decrypted for agent consumption
      assert v3_auth["auth_password"] == "authpass123"
      assert v3_auth["priv_protocol"] == "AES-256"
      assert v3_auth["priv_password"] == "privpass456"
    end

    @tag :integration
    test "refuses to compile an SNMPv3 target whose broker level is unrecognised" do
      actor = SystemActor.system(:test)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SNMP Level #{System.unique_integer([:positive])}",
            provider: "snmp",
            credential_kind: :snmp,
            secret_payload:
              Jason.encode!(%{
                "username" => "snmpuser",
                "security_level" => "super-safe",
                "auth_protocol" => "sha",
                "auth_password" => "authpass123",
                "priv_protocol" => "aes",
                "priv_password" => "privpass456"
              })
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Refused Levels #{System.unique_integer([:positive])}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Downgraded Router",
            host: "10.0.0.9",
            port: 161,
            version: :v3,
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string,
            snmp_target_id: target.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)
      assert config["targets"] == []
    end

    @tag :integration
    test "returns target credentials from network credential broker secret" do
      actor = SystemActor.system(:test)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SNMP Community #{System.unique_integer([:positive])}",
            provider: "snmp",
            credential_kind: :opaque,
            secret_payload: "broker-public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Brokered SNMP #{System.unique_integer([:positive])}",
            poll_interval: 30,
            timeout: 10,
            retries: 2,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Brokered Router",
            host: "192.168.1.50",
            port: 161,
            version: :v2c,
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)

      assert config["enabled"] == true
      assert [%{"name" => "Brokered_Router", "community" => "broker-public"}] = config["targets"]
    end

    @tag :integration
    test "does not compile external secret references into plaintext SNMP target config" do
      actor = SystemActor.system(:test)
      unique_id = System.unique_integer([:positive])

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "External SNMP Community #{unique_id}",
            provider: "snmp",
            credential_kind: :opaque,
            source_type: :external_reference,
            external_secret_ref: "secret/data/snmp/#{unique_id}",
            metadata: %{"stub_secret_value" => "external-public-#{unique_id}"},
            resolution_location: :agent
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "External Brokered SNMP #{unique_id}",
            poll_interval: 30,
            timeout: 10,
            retries: 2,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "External Brokered Router #{unique_id}",
            host: "192.0.2.50",
            port: 161,
            version: :v2c,
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)

      refute inspect(config) =~ "external-public-#{unique_id}"
      assert config["targets"] == []

      refute Enum.any?(
               config["targets"],
               &(&1["name"] == "External Brokered Router #{unique_id}")
             )
    end
  end

  describe "management device fallback" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      ConfigServer.invalidate(:snmp)
      actor = SystemActor.system(:test)

      {:ok, actor: actor}
    end

    @tag :integration
    test "SNMP target for device with management_device_id uses management device IP", %{
      actor: actor
    } do
      uniq = System.unique_integer([:positive, :monotonic])
      parent_uid = "sr:" <> Ecto.UUID.generate()
      child_uid = "sr:" <> Ecto.UUID.generate()
      parent_ip = unique_test_ip(172, 21, uniq)
      child_ip = unique_test_ip(198, 19, uniq + 1)

      # Create parent (management) device at reachable IP
      {:ok, _parent} =
        Device
        |> Ash.Changeset.for_create(:create, %{uid: parent_uid, ip: parent_ip})
        |> Ash.create(actor: actor)

      # Create child device with unreachable IP, pointing to parent
      {:ok, child} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: child_uid,
          ip: child_ip,
          management_device_id: parent_uid,
          discovery_sources: ["mapper"]
        })
        |> Ash.create(actor: actor)

      assert child.management_device_id == parent_uid

      # The management device IP should be used when the SNMP compiler
      # resolves the polling host for this device
      query =
        Device
        |> Ash.Query.filter(uid == ^child_uid)
        |> Ash.Query.for_read(:read, %{}, actor: actor)
        |> Ash.Query.limit(1)

      {:ok, [loaded_child]} = ServiceRadar.Ash.Page.unwrap(Ash.read(query, actor: actor))
      assert loaded_child.management_device_id == parent_uid
    end

    @tag :integration
    test "SNMP target for device without management_device_id uses own IP", %{actor: actor} do
      device_uid = "sr:" <> Ecto.UUID.generate()
      device_ip = "10.0.0.#{rem(System.unique_integer([:positive]), 200) + 20}"

      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: device_uid,
          ip: device_ip,
          discovery_sources: ["mapper"]
        })
        |> Ash.create(actor: actor)

      assert device.management_device_id == nil
      assert device.ip == device_ip
    end

    @tag :integration
    test "SNMP target prefers confirmed private IP alias when canonical IP is public", %{
      actor: actor
    } do
      uid = "sr:" <> Ecto.UUID.generate()
      public_ip = "198.51.100.#{rem(System.unique_integer([:positive]), 200) + 1}"
      hostname = "alias-host-" <> Integer.to_string(System.unique_integer([:positive]))

      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: uid,
          hostname: hostname,
          ip: public_ip,
          discovery_sources: ["mapper"]
        })
        |> Ash.create(actor: actor)

      {:ok, template} =
        SNMPOIDTemplate
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Alias Host Template #{System.unique_integer([:positive])}",
            vendor: "custom",
            category: "interface",
            oids: [
              %{
                oid: ".1.3.6.1.2.1.2.2.1.10.1",
                name: "ifInOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              }
            ]
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Alias Host Profile #{System.unique_integer([:positive])}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            target_query: ~s(in:devices hostname:"#{hostname}"),
            oid_template_ids: [template.id],
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: device.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: "192.168.10.1",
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

      {:ok, config} = SNMPCompiler.compile_profile(profile, actor)

      assert config["enabled"] == true
      assert [%{"host" => "192.168.10.1"}] = config["targets"]
    end
  end

  describe "resolve_profile/2" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "returns nil when no profiles exist" do
      # Schema determined by DB connection
      actor = SystemActor.system(:test)
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      result = SNMPCompiler.resolve_profile(nil, nil, actor)
      assert is_nil(result)
    end

    @tag :integration
    test "returns default profile when no targeting matches" do
      # Schema determined by DB connection
      actor = SystemActor.system(:test)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Default SNMP #{System.unique_integer([:positive])}",
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      result = SNMPCompiler.resolve_profile("some-device-uid", nil, actor)
      assert result.id == profile.id
      assert result.is_default == true
    end
  end

  describe "resolve_profile/3 agent_ids gating" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "empty agent_ids: default profile applies to every agent (legacy)" do
      actor = SystemActor.system(:test)
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      profile = create_default_profile(actor, agent_ids: [])

      # No agent_id and arbitrary agent ids both resolve the default profile.
      assert SNMPCompiler.resolve_profile("device-uid", nil, actor).id == profile.id
      assert SNMPCompiler.resolve_profile("device-uid", "agent-a", actor).id == profile.id
      assert SNMPCompiler.resolve_profile("device-uid", "agent-b", actor).id == profile.id
    end

    @tag :integration
    test "non-empty agent_ids: default profile applies only to listed agents" do
      actor = SystemActor.system(:test)
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      profile = create_default_profile(actor, agent_ids: ["agent-a"])

      # Listed agent gets the profile.
      assert SNMPCompiler.resolve_profile("device-uid", "agent-a", actor).id == profile.id

      # Unlisted agent does NOT resolve the profile (falls through to disabled).
      assert is_nil(SNMPCompiler.resolve_profile("device-uid", "agent-b", actor))
    end

    @tag :integration
    test "profile_applies_to_agent?/2 gate semantics" do
      assert SNMPCompiler.profile_applies_to_agent?(%{agent_ids: []}, "anything")
      assert SNMPCompiler.profile_applies_to_agent?(%{agent_ids: []}, nil)
      assert SNMPCompiler.profile_applies_to_agent?(%{agent_ids: ["a", "b"]}, "a")
      refute SNMPCompiler.profile_applies_to_agent?(%{agent_ids: ["a", "b"]}, "c")
      refute SNMPCompiler.profile_applies_to_agent?(%{agent_ids: ["a"]}, nil)
    end
  end

  describe "compile/3 agent_ids gating" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "agent not in agent_ids resolves disabled config" do
      actor = SystemActor.system(:test)
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      create_default_profile(actor, agent_ids: ["agent-a"])

      # Unlisted agent -> disabled config (no profile, no targets).
      {:ok, config} = SNMPCompiler.compile("default", "agent-b", actor: actor)
      assert config["enabled"] == false
      assert config["profile_id"] == nil
      assert config["targets"] == []
    end

    @tag :integration
    test "agent in agent_ids resolves the profile" do
      actor = SystemActor.system(:test)
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      profile = create_default_profile(actor, agent_ids: ["agent-a"])

      {:ok, config} = SNMPCompiler.compile("default", "agent-a", actor: actor)
      assert config["profile_id"] == profile.id
      assert config["profile_name"] == profile.name
    end

    @tag :integration
    test "empty agent_ids preserves legacy behavior for all agents" do
      actor = SystemActor.system(:test)
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      profile = create_default_profile(actor, agent_ids: [])

      for agent_id <- [nil, "agent-a", "agent-b"] do
        {:ok, config} = SNMPCompiler.compile("default", agent_id, actor: actor)
        assert config["profile_id"] == profile.id
      end
    end
  end

  defp create_read_failure_template(name, actor) do
    SNMPOIDTemplate
    |> Ash.Changeset.for_create(:create, %{
      name: name,
      vendor: "custom",
      category: "interface",
      oids: [
        %{
          oid: ".1.3.6.1.2.1.2.2.1.10.1",
          name: "ifInOctets",
          data_type: "counter",
          scale: 1.0,
          delta: true
        }
      ]
    })
    |> Ash.create(actor: actor)
  end

  defp create_targeting_profile(hostname, template, actor) do
    SNMPProfile
    |> Ash.Changeset.for_create(:create, %{
      name: "Read Failure Targeting #{System.unique_integer([:positive])}",
      poll_interval: 60,
      timeout: 5,
      retries: 3,
      enabled: true,
      target_query: ~s(in:devices hostname:"#{hostname}"),
      oid_template_ids: [template.id],
      version: :v2c,
      community: "public"
    })
    |> Ash.create(actor: actor)
  end

  defp set_profile_as_default(profile, actor) do
    profile
    |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
    |> Ash.update(actor: actor)
  end

  defp create_default_profile(actor, opts) do
    agent_ids = Keyword.get(opts, :agent_ids, [])

    {:ok, profile} =
      SNMPProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Agent Gating Profile #{System.unique_integer([:positive])}",
          is_default: false,
          enabled: true,
          agent_ids: agent_ids
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, profile} =
      profile
      |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
      |> Ash.update(actor: actor)

    profile
  end

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      actor = SystemActor.system(:snmp_dedup_test)
      unique = System.unique_integer([:positive])
      partition = "snmp-dedup-#{unique}"
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, template} =
        SNMPOIDTemplate
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Dedup Template #{unique}",
            vendor: "custom",
            category: "interface",
            oids: [
              %{
                oid: ".1.3.6.1.2.1.2.2.1.10.1",
                name: "ifInOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              }
            ]
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, actor: actor, unique: unique, partition: partition, template: template}
    end

    @tag :integration
    test "partitions pinned multi-agent targets, honors device affinity, and dedups explicit+query hosts",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-dedup-a-#{unique}"
      agent_b = "agent-dedup-b-#{unique}"
      tag_val = "dedup-pinned-#{unique}"

      devices =
        for i <- 1..8 do
          affinity =
            case i do
              1 -> agent_b
              2 -> agent_a
              3 -> "agent-outside-#{unique}"
              _ -> nil
            end

          {:ok, device} =
            Device
            |> Ash.Changeset.for_create(
              :create,
              %{
                uid: "sr:dedup-#{unique}-#{i}",
                hostname: "dedup-#{unique}-#{i}.example.com",
                ip: "192.0.2.#{i}",
                partition: partition,
                agent_id: affinity,
                tags: %{"dedup_group" => tag_val},
                created_time: DateTime.utc_now(),
                modified_time: DateTime.utc_now()
              },
              actor: actor
            )
            |> Ash.create(actor: actor)

          device
        end

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Dedup Pinned #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            agent_ids: [agent_a, agent_b],
            target_query: ~s(in:devices tags.dedup_group:"#{tag_val}"),
            oid_template_ids: [template.id],
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      # Explicit SNMPTarget sharing host with device 1 (which has affinity to agent_b).
      [affinity_b_device, affinity_a_device | _rest] = devices

      {:ok, explicit_target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ExplicitOverlap#{unique}",
            host: affinity_b_device.ip,
            snmp_profile_id: profile.id,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ifInOctets",
            oid: ".1.3.6.1.2.1.2.2.1.10.1",
            snmp_target_id: explicit_target.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _} = set_profile_as_default(profile, actor)

      log =
        capture_log(fn ->
          {:ok, config_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
          {:ok, config_b} = SNMPCompiler.compile(partition, agent_b, actor: actor)

          hosts_a = MapSet.new(config_a["targets"], & &1["host"])
          hosts_b = MapSet.new(config_b["targets"], & &1["host"])
          all_hosts = MapSet.new(devices, & &1.ip)

          # Exact disjoint partition: every host polled once, zero overlap.
          assert MapSet.disjoint?(hosts_a, hosts_b)
          assert MapSet.union(hosts_a, hosts_b) == all_hosts

          # Device affinity keeps reachability, including explicit+query overlap.
          assert MapSet.member?(hosts_b, affinity_b_device.ip)
          refute MapSet.member?(hosts_a, affinity_b_device.ip)
          assert MapSet.member?(hosts_a, affinity_a_device.ip)
          refute MapSet.member?(hosts_b, affinity_a_device.ip)

          # Explicit target won on agent_b (primary in merge_targets).
          overlap_target = Enum.find(config_b["targets"], &(&1["host"] == affinity_b_device.ip))
          assert overlap_target["id"] == explicit_target.id
        end)

      refute log =~ "SNMP profile assigns the same targets to multiple agents"
    end

    @tag :integration
    test "fails over pinned pool when a peer is offline, includes requesting agent, and shards unpinned online agents",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-live-a-#{unique}"
      agent_b = "agent-live-b-#{unique}"
      tag_val = "dedup-live-#{unique}"

      devices =
        for i <- 1..10 do
          affinity =
            case i do
              1 -> agent_b
              2 -> agent_a
              _ -> nil
            end

          {:ok, device} =
            Device
            |> Ash.Changeset.for_create(
              :create,
              %{
                uid: "sr:dedup-live-#{unique}-#{i}",
                hostname: "dedup-live-#{unique}-#{i}.example.com",
                ip: "198.51.100.#{i}",
                agent_id: affinity,
                tags: %{"dedup_live" => tag_val},
                created_time: DateTime.utc_now(),
                modified_time: DateTime.utc_now()
              },
              actor: actor
            )
            |> Ash.create(actor: actor)

          device
        end

      all_hosts = MapSet.new(devices, & &1.ip)

      {:ok, pinned} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Dedup Failover #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            agent_ids: [agent_a, agent_b],
            target_query: ~s(in:devices tags.dedup_live:"#{tag_val}"),
            oid_template_ids: [template.id],
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _} = set_profile_as_default(pinned, actor)

      # Only agent_a is online: agent_a takes over all targets (failover).
      _session_a = register_online_agent_session!(partition, agent_a)
      {:ok, failover_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
      assert MapSet.new(failover_a["targets"], & &1["host"]) == all_hosts

      # agent_b requests config before its session finishes registering: pool still includes both.
      {:ok, stale_b} = SNMPCompiler.compile(partition, agent_b, actor: actor)
      stale_b_hosts = MapSet.new(stale_b["targets"], & &1["host"])
      assert MapSet.member?(stale_b_hosts, "198.51.100.1")
      refute MapSet.member?(stale_b_hosts, "198.51.100.2")

      # Unpin profile and bring agent_b online: both online agents split targets with zero overlap.
      {:ok, _} =
        pinned
        |> Ash.Changeset.for_update(:update, %{agent_ids: []}, actor: actor)
        |> Ash.update(actor: actor)

      _session_b = register_online_agent_session!(partition, agent_b)
      {:ok, unpinned_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
      {:ok, unpinned_b} = SNMPCompiler.compile(partition, agent_b, actor: actor)

      hosts_a = MapSet.new(unpinned_a["targets"], & &1["host"])
      hosts_b = MapSet.new(unpinned_b["targets"], & &1["host"])
      assert MapSet.disjoint?(hosts_a, hosts_b)
      assert MapSet.union(hosts_a, hosts_b) == all_hosts
    end

    @tag :integration
    test "an agent resolving a higher-priority profile never claims default-profile targets",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-prio-a-#{unique}"
      agent_b = "agent-prio-b-#{unique}"
      tag_val = "dedup-prio-#{unique}"

      {:ok, host_b} =
        create_dedup_device(actor, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "prio-host-b-#{unique}.example.com",
          ip: "203.0.113.200",
          tags: %{"prio_host" => tag_val}
        })

      devices =
        for i <- 1..4 do
          {:ok, device} =
            create_dedup_device(actor, %{
              uid: "sr:prio-#{unique}-#{i}",
              hostname: "prio-#{unique}-#{i}.example.com",
              ip: "203.0.113.#{i}",
              agent_id: if(i == 1, do: agent_b),
              tags: %{"prio_group" => tag_val}
            })

          device
        end

      {:ok, _agent_b_record} =
        ServiceRadar.Infrastructure.Agent
        |> Ash.Changeset.for_create(:register_connected, %{
          uid: agent_b,
          name: agent_b,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["snmp"],
          device_uid: host_b.uid
        })
        |> Ash.create(actor: actor)

      {:ok, default_profile} =
        create_dedup_profile(actor, %{
          name: "Prio Default #{unique}",
          target_query: ~s(in:devices tags.prio_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(default_profile, actor)

      {:ok, high_profile} =
        create_dedup_profile(actor, %{
          name: "Prio High #{unique}",
          priority: 100,
          target_query: ~s(in:devices tags.prio_host:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      _session_a = register_online_agent_session!(partition, agent_a)
      _session_b = register_online_agent_session!(partition, agent_b)

      assert {:ok, %{id: high_id}} =
               SNMPCompiler.fetch_profile(host_b.uid, agent_b, actor)

      assert high_id == high_profile.id

      {:ok, config_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)

      assert config_a["profile_id"] == default_profile.id
      assert MapSet.new(config_a["targets"], & &1["host"]) == MapSet.new(devices, & &1.ip)
    end

    @tag :integration
    test "devices polled through one management device land on a single agent",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-mgmt-a-#{unique}"
      agent_b = "agent-mgmt-b-#{unique}"
      tag_val = "dedup-mgmt-#{unique}"

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:mgmt-#{unique}",
          hostname: "mgmt-#{unique}.example.com",
          ip: "192.0.2.250"
        })

      for {suffix, affinity} <- [{"a", agent_a}, {"b", agent_b}] do
        {:ok, _device} =
          create_dedup_device(actor, %{
            uid: "sr:mgmt-child-#{unique}-#{suffix}",
            hostname: "mgmt-child-#{unique}-#{suffix}.example.com",
            ip: "198.51.100.2#{if suffix == "a", do: 1, else: 2}",
            management_device_id: management.uid,
            agent_id: affinity,
            tags: %{"mgmt_group" => tag_val}
          })
      end

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Mgmt Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.mgmt_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      polled_on =
        for {agent, config} <- [{agent_a, config_a}, {agent_b, config_b}],
            target <- config["targets"],
            target["host"] == management.ip,
            uniq: true,
            do: agent

      assert length(polled_on) == 1
    end

    @tag :integration
    test "devices polled through one management device with disjoint credentials share one agent",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-mgmtcred-a-#{unique}"
      agent_b = "agent-mgmtcred-b-#{unique}"
      tag_val = "dedup-mgmtcred-#{unique}"
      vendor_a = "Example Mgmt Cred Vendor A #{unique}"
      vendor_b = "Example Mgmt Cred Vendor B #{unique}"
      secret_a = create_snmp_secret("Mgmt Cred A #{unique}", "mgmtcred-a-community", actor)
      secret_b = create_snmp_secret("Mgmt Cred B #{unique}", "mgmtcred-b-community", actor)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:mgmtcred-#{unique}",
          hostname: "mgmtcred-#{unique}.example.com",
          ip: "192.0.2.249"
        })

      for {suffix, vendor, ip} <- [
            {"a", vendor_a, "198.51.100.23"},
            {"b", vendor_b, "198.51.100.24"}
          ] do
        {:ok, _device} =
          create_dedup_device(actor, %{
            uid: "sr:mgmtcred-child-#{unique}-#{suffix}",
            hostname: "mgmtcred-child-#{unique}-#{suffix}.example.com",
            ip: ip,
            management_device_id: management.uid,
            vendor_name: vendor,
            tags: %{"mgmtcred_group" => tag_val}
          })
      end

      create_agent_snmp_rule!(actor, "Mgmt Cred A rule #{unique}", agent_a, vendor_a, secret_a)
      create_agent_snmp_rule!(actor, "Mgmt Cred B rule #{unique}", agent_b, vendor_b, secret_b)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Mgmt Cred Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.mgmtcred_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      polled_on =
        for {agent, config} <- [{agent_a, config_a}, {agent_b, config_b}],
            target <- config["targets"],
            target["host"] == management.ip,
            do: {agent, target["community"]}

      assert polled_on == [{agent_a, "mgmtcred-a-community"}]
    end

    @tag :integration
    test "an explicit target matches inventory hostnames case-insensitively for affinity",
         %{actor: actor, unique: unique, template: template} do
      hostname = "Case-Host-#{unique}.Example.COM"
      explicit_host = String.downcase(hostname)

      {agent_a, agent_b} = hash_ordered_agents("agent-case-#{unique}", "host:192.0.2.240")

      {:ok, _device} =
        create_dedup_device(actor, %{
          uid: "sr:case-#{unique}",
          hostname: hostname,
          ip: "192.0.2.240",
          agent_id: agent_b
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Case Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.case_group:"unmatched-#{unique}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "CaseExplicit#{unique}",
            host: explicit_host,
            snmp_profile_id: profile.id,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{name: "ifInOctets", oid: ".1.3.6.1.2.1.2.2.1.10.1", snmp_target_id: target.id},
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert Enum.map(config_b["targets"], & &1["id"]) == [target.id]
      assert config_a["targets"] == []
    end

    @tag :integration
    test "query and explicit targets polled on a preferred alias keep the device's affinity",
         %{actor: actor, unique: unique, template: template} do
      alias_host = "10.77.0.1"
      tag_val = "dedup-alias-#{unique}"

      {agent_a, agent_b} = hash_ordered_agents("agent-alias-#{unique}", "host:" <> alias_host)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:alias-#{unique}",
          hostname: "alias-#{unique}.example.com",
          ip: "203.0.113.77",
          agent_id: agent_b,
          tags: %{"alias_group" => tag_val}
        })

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: device.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: alias_host,
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _confirmed} =
        DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Alias Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.alias_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "AliasExplicit#{unique}",
            host: alias_host,
            snmp_profile_id: profile.id,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{name: "ifInOctets", oid: ".1.3.6.1.2.1.2.2.1.10.1", snmp_target_id: target.id},
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert config_a["targets"] == []
      assert [%{"host" => ^alias_host}] = config_b["targets"]
    end

    @tag :integration
    test "a query device stored with an uppercase IPv6 address keeps its rule-scoped owner",
         %{actor: actor, unique: unique, template: template} do
      assert_rule_owner_for_mixed_case_host(
        actor,
        "v6ip-#{unique}",
        template,
        "2001:DB8::1",
        %{ip: "2001:DB8::1"}
      )
    end

    @tag :integration
    test "a query device polled on a mixed-case IPv6 alias keeps its rule-scoped owner",
         %{actor: actor, unique: unique, template: template} do
      assert_rule_owner_for_mixed_case_host(
        actor,
        "v6alias-#{unique}",
        template,
        "FD00::AB",
        %{ip: "203.0.113.78"},
        "FD00::AB"
      )
    end

    @tag :integration
    test "an online agent without the snmp capability never owns targets",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-cap-a-#{unique}"
      agent_c = "agent-cap-c-#{unique}"
      tag_val = "dedup-cap-#{unique}"

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:cap-#{unique}",
          hostname: "cap-#{unique}.example.com",
          ip: "198.51.100.90",
          agent_id: agent_c,
          tags: %{"cap_group" => tag_val}
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Cap Default #{unique}",
          target_query: ~s(in:devices tags.cap_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      _session_a = register_online_agent_session!(partition, agent_a)
      _session_c = register_online_agent_session!(partition, agent_c, ["sysmon"])

      {:ok, config_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
      {:ok, config_c} = SNMPCompiler.compile(partition, agent_c, actor: actor)

      assert Enum.map(config_a["targets"], & &1["host"]) == [device.ip]
      assert config_c["targets"] == []

      {:ok, _} =
        profile
        |> Ash.Changeset.for_update(
          :update,
          %{agent_ids: ["agent-cap-offline-#{unique}", agent_c]},
          actor: actor
        )
        |> Ash.update(actor: actor)

      {:ok, pinned_c} = SNMPCompiler.compile(partition, agent_c, actor: actor)

      assert pinned_c["targets"] == []
    end

    @tag :integration
    test "a device whose only credential rule is scoped to one agent is owned by that agent",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-rule-a-#{unique}"
      agent_b = "agent-rule-b-#{unique}"
      vendor = "Example Scoped Vendor #{unique}"
      tag_val = "dedup-rule-#{unique}"
      secret = create_snmp_secret("Scoped #{unique}", "scoped-community", actor)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:rule-#{unique}",
          hostname: "rule-#{unique}.example.com",
          ip: "198.51.100.91",
          agent_id: agent_b,
          vendor_name: vendor,
          tags: %{"rule_group" => tag_val}
        })

      NetworkCredentialRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Scoped rule #{unique}",
          provider: "snmp",
          auth_method: :community,
          purpose: "snmp_monitoring",
          target_query: ~s(in:devices vendor_name:"#{vendor}"),
          scope_type: :agent,
          scope_value: agent_a,
          secret_id: secret.id
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Rule Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.rule_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"host" => host, "community" => "scoped-community"}] = config_a["targets"]
      assert host == device.ip
      assert config_b["targets"] == []
    end

    @tag :integration
    test "an explicit address is owned with the devices polled on it, not its device's alias",
         %{actor: actor, unique: unique, template: template} do
      management_ip = "203.0.113.80"
      management_alias = "10.77.0.2"
      tag_val = "dedup-mgmtaddr-#{unique}"

      {agent_a, agent_b} =
        hash_ordered_agents("agent-mgmtaddr-#{unique}", "host:" <> management_alias)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:mgmtaddr-#{unique}",
          hostname: "mgmtaddr-#{unique}.example.com",
          ip: management_ip
        })

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: management.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: management_alias,
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _confirmed} =
        DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:mgmtaddr-child-#{unique}",
          hostname: "mgmtaddr-child-#{unique}.example.com",
          ip: "198.51.100.80",
          management_device_id: management.uid,
          agent_id: agent_b,
          tags: %{"mgmtaddr_group" => tag_val}
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "MgmtAddr Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.mgmtaddr_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "MgmtAddrExplicit#{unique}", management_ip, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      polled_on =
        for {agent, config} <- [{agent_a, config_a}, {agent_b, config_b}],
            target <- config["targets"],
            target["host"] == management_ip,
            do: agent

      assert [_owner] = polled_on
    end

    @tag :integration
    test "an agent-scoped rule decides ownership only when no other credential applies",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-need-a-#{unique}"
      agent_b = "agent-need-b-#{unique}"
      vendor = "Example Need Vendor #{unique}"
      tag_val = "dedup-need-#{unique}"
      secret = create_snmp_secret("Need #{unique}", "need-community", actor)

      create_agent_snmp_rule!(actor, "Need rule #{unique}", agent_a, vendor, secret)

      {:ok, overridden} =
        create_dedup_device(actor, %{
          uid: "sr:need-override-#{unique}",
          hostname: "need-override-#{unique}.example.com",
          ip: "198.51.100.101",
          agent_id: agent_b,
          vendor_name: vendor,
          tags: %{"need_group" => tag_val}
        })

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: overridden.uid, version: :v2c, community: "override-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      {:ok, rule_only} =
        create_dedup_device(actor, %{
          uid: "sr:need-rule-#{unique}",
          hostname: "need-rule-#{unique}.example.com",
          ip: "198.51.100.102",
          agent_id: agent_b,
          vendor_name: vendor,
          tags: %{"need_group" => tag_val}
        })

      {:ok, explicit_device} =
        create_dedup_device(actor, %{
          uid: "sr:need-explicit-#{unique}",
          hostname: "need-explicit-#{unique}.example.com",
          ip: "198.51.100.103",
          agent_id: agent_b,
          vendor_name: vendor
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Need Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.need_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      explicit_target(
        profile,
        "NeedExplicit#{unique}",
        explicit_device.ip,
        %{community: "target-community"},
        actor
      )

      polled_hosts = fn agent ->
        {:ok, config} = SNMPCompiler.compile(nil, agent, actor: actor)
        MapSet.new(config["targets"], & &1["host"])
      end

      assert polled_hosts.(agent_a) == MapSet.new([rule_only.ip])
      assert polled_hosts.(agent_b) == MapSet.new([overridden.ip, explicit_device.ip])

      {:ok, _} =
        profile
        |> Ash.Changeset.for_update(:update, %{community: "profile-community"}, actor: actor)
        |> Ash.update(actor: actor)

      assert polled_hosts.(agent_a) == MapSet.new()

      assert polled_hosts.(agent_b) ==
               MapSet.new([overridden.ip, rule_only.ip, explicit_device.ip])
    end

    @tag :integration
    test "a rule for a device the profile does not compile never claims its shared endpoint",
         %{actor: actor, unique: unique, template: template} do
      vendor = "Example Sibling Vendor #{unique}"
      tag_val = "dedup-sibling-#{unique}"
      secret = create_snmp_secret("Sibling #{unique}", "sibling-community", actor)
      management_ip = "192.0.2.81"

      {agent_a, agent_b} =
        hash_ordered_agents("agent-sibling-#{unique}", "host:" <> management_ip)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:sibling-mgmt-#{unique}",
          hostname: "sibling-mgmt-#{unique}.example.com",
          ip: management_ip
        })

      {:ok, compiled} =
        create_dedup_device(actor, %{
          uid: "sr:sibling-compiled-#{unique}",
          hostname: "sibling-compiled-#{unique}.example.com",
          ip: "198.51.100.111",
          management_device_id: management.uid,
          agent_id: agent_b,
          tags: %{"sibling_group" => tag_val}
        })

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: compiled.uid, version: :v2c, community: "override-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      {:ok, _sibling} =
        create_dedup_device(actor, %{
          uid: "sr:sibling-other-#{unique}",
          hostname: "sibling-other-#{unique}.example.com",
          ip: "198.51.100.112",
          management_device_id: management.uid,
          agent_id: agent_a,
          vendor_name: vendor
        })

      create_agent_snmp_rule!(actor, "Sibling rule #{unique}", agent_a, vendor, secret)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Sibling Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.sibling_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert config_a["targets"] == []

      assert [%{"host" => ^management_ip, "community" => "override-community"}] =
               config_b["targets"]
    end

    @tag :integration
    test "an explicit target's credential rule decides its endpoint over a replaced query target",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-explicitrule-a-#{unique}"
      agent_b = "agent-explicitrule-b-#{unique}"
      management_vendor = "Example Explicit Mgmt Vendor #{unique}"
      child_vendor = "Example Explicit Child Vendor #{unique}"
      tag_val = "dedup-explicitrule-#{unique}"
      management_ip = "192.0.2.82"
      secret_a = create_snmp_secret("ExplicitRule A #{unique}", "explicit-a-community", actor)
      secret_b = create_snmp_secret("ExplicitRule B #{unique}", "explicit-b-community", actor)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:explicitrule-mgmt-#{unique}",
          hostname: "explicitrule-mgmt-#{unique}.example.com",
          ip: management_ip,
          vendor_name: management_vendor
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:explicitrule-child-#{unique}",
          hostname: "explicitrule-child-#{unique}.example.com",
          ip: "198.51.100.121",
          management_device_id: management.uid,
          agent_id: agent_b,
          vendor_name: child_vendor,
          tags: %{"explicitrule_group" => tag_val}
        })

      create_agent_snmp_rule!(
        actor,
        "ExplicitRule mgmt #{unique}",
        agent_a,
        management_vendor,
        secret_a
      )

      create_agent_snmp_rule!(
        actor,
        "ExplicitRule child #{unique}",
        agent_b,
        child_vendor,
        secret_b
      )

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "ExplicitRule Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.explicitrule_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      target = explicit_target(profile, "ExplicitRule#{unique}", management_ip, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      target_id = target.id

      assert [%{"id" => ^target_id, "community" => "explicit-a-community"}] =
               config_a["targets"]

      assert config_b["targets"] == []
    end

    @tag :integration
    test "an explicit target that resolves no credential leaves its endpoint to a credentialed query target",
         %{actor: actor, unique: unique, template: template} do
      child_vendor = "Example Uncred Child Vendor #{unique}"
      tag_val = "dedup-uncred-#{unique}"
      management_ip = "192.0.2.83"
      secret_b = create_snmp_secret("Uncred B #{unique}", "uncred-b-community", actor)

      {agent_a, agent_b} = hash_ordered_agents("agent-uncred-#{unique}", "host:" <> management_ip)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:uncred-mgmt-#{unique}",
          hostname: "uncred-mgmt-#{unique}.example.com",
          ip: management_ip
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:uncred-child-#{unique}",
          hostname: "uncred-child-#{unique}.example.com",
          ip: "198.51.100.131",
          management_device_id: management.uid,
          agent_id: agent_a,
          vendor_name: child_vendor,
          tags: %{"uncred_group" => tag_val}
        })

      create_agent_snmp_rule!(actor, "Uncred child #{unique}", agent_b, child_vendor, secret_b)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Uncred Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.uncred_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "Uncred#{unique}", management_ip, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert config_a["targets"] == []

      assert [%{"host" => ^management_ip, "community" => "uncred-b-community"}] =
               config_b["targets"]
    end

    @tag :integration
    test "query devices of a profile with no template OIDs never decide an explicit target's owner",
         %{actor: actor, unique: unique} do
      device_ip = "192.0.2.84"

      {agent_a, agent_b} = hash_ordered_agents("agent-nooid-#{unique}", "host:" <> device_ip)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:nooid-#{unique}",
          hostname: "nooid-#{unique}.example.com",
          ip: device_ip,
          agent_id: agent_b
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:nooid-child-#{unique}",
          hostname: "nooid-child-#{unique}.example.com",
          ip: "198.51.100.141",
          management_device_id: device.uid,
          agent_id: agent_a
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "NoOid Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          oid_template_ids: []
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      target = explicit_target(profile, "NoOid#{unique}", device_ip, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert config_a["targets"] == []
      assert Enum.map(config_b["targets"], & &1["id"]) == [target.id]
    end

    @tag :integration
    test "an explicit hostname its device's managed children are polled on has one owner",
         %{actor: actor, unique: unique, template: template} do
      management_alias = "10.77.0.3"
      management_hostname = "mgmtname-#{unique}.example.com"
      tag_val = "dedup-mgmtname-#{unique}"

      {agent_a, agent_b} =
        hash_ordered_agents("agent-mgmtname-#{unique}", "host:" <> management_alias)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:mgmtname-#{unique}",
          hostname: management_hostname
        })

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: management.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: management_alias,
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _confirmed} =
        DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:mgmtname-child-#{unique}",
          hostname: "mgmtname-child-#{unique}.example.com",
          ip: "198.51.100.151",
          management_device_id: management.uid,
          agent_id: agent_b,
          tags: %{"mgmtname_group" => tag_val}
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "MgmtName Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.mgmtname_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "MgmtName#{unique}", management_hostname, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      polled_on =
        for {agent, config} <- [{agent_a, config_a}, {agent_b, config_b}],
            target <- config["targets"],
            target["host"] == management_hostname,
            do: agent

      assert [_owner] = polled_on
    end

    @tag :integration
    test "targets sharing an endpoint that no one agent can poll go to the agents that can",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-splitend-a-#{unique}"
      agent_b = "agent-splitend-b-#{unique}"
      vendor_a = "Example Split Vendor A #{unique}"
      vendor_b = "Example Split Vendor B #{unique}"
      management_ip = "198.51.100.198"
      management_hostname = "splitend-#{unique}.example.com"
      tag_val = "dedup-splitend-#{unique}"

      secret_a = create_snmp_secret("Split A #{unique}", "split-a-community", actor)
      secret_b = create_snmp_secret("Split B #{unique}", "split-b-community", actor)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:splitend-#{unique}",
          hostname: management_hostname,
          ip: management_ip,
          vendor_name: vendor_a
        })

      {:ok, child} =
        create_dedup_device(actor, %{
          uid: "sr:splitend-child-#{unique}",
          hostname: "splitend-child-#{unique}.example.com",
          ip: "198.51.100.197",
          management_device_id: management.uid,
          agent_id: agent_b,
          vendor_name: vendor_b,
          tags: %{"splitend_group" => tag_val}
        })

      create_agent_snmp_rule!(actor, "Split A rule #{unique}", agent_a, vendor_a, secret_a)
      create_agent_snmp_rule!(actor, "Split B rule #{unique}", agent_b, vendor_b, secret_b)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Split Endpoint Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.splitend_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "SplitEnd#{unique}", management_hostname, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"host" => ^management_hostname, "community" => "split-a-community"}] =
               config_a["targets"]

      assert [
               %{
                 "id" => child_id,
                 "host" => ^management_ip,
                 "community" => "split-b-community"
               }
             ] = config_b["targets"]

      assert child_id == child.uid
    end

    @tag :integration
    test "an unrestricted target on a split endpoint keeps its own agent's affinity",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-splitany-a-#{unique}"
      agent_b = "agent-splitany-b-#{unique}"
      agent_c = "agent-splitany-c-#{unique}"
      vendor_a = "Example Split Any Vendor A #{unique}"
      vendor_b = "Example Split Any Vendor B #{unique}"
      management_ip = "198.51.100.196"
      management_hostname = "splitany-#{unique}.example.com"
      third_hostname = "splitany-third-#{unique}.example.com"
      tag_val = "dedup-splitany-#{unique}"

      secret_a = create_snmp_secret("Split Any A #{unique}", "any-a-community", actor)
      secret_b = create_snmp_secret("Split Any B #{unique}", "any-b-community", actor)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:splitany-#{unique}",
          hostname: management_hostname,
          ip: management_ip,
          vendor_name: vendor_a
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:splitany-child-#{unique}",
          hostname: "splitany-child-#{unique}.example.com",
          ip: "198.51.100.195",
          management_device_id: management.uid,
          agent_id: agent_b,
          vendor_name: vendor_b,
          tags: %{"splitany_group" => tag_val}
        })

      {:ok, third} =
        create_dedup_device(actor, %{
          uid: "sr:splitany-third-#{unique}",
          hostname: third_hostname,
          ip: "198.51.100.194",
          management_device_id: management.uid,
          agent_id: agent_c
        })

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: third.uid, version: :v2c, community: "any-c-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      create_agent_snmp_rule!(actor, "Split Any A rule #{unique}", agent_a, vendor_a, secret_a)
      create_agent_snmp_rule!(actor, "Split Any B rule #{unique}", agent_b, vendor_b, secret_b)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Split Any Pinned #{unique}",
          agent_ids: [agent_a, agent_b, agent_c],
          community: nil,
          target_query: ~s(in:devices tags.splitany_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "SplitAnyMgmt#{unique}", management_hostname, %{}, actor)
      explicit_target(profile, "SplitAnyThird#{unique}", third_hostname, %{}, actor)

      {:ok, config_c} = SNMPCompiler.compile(nil, agent_c, actor: actor)

      assert [%{"host" => ^third_hostname, "community" => "any-c-community"}] =
               config_c["targets"]

      for agent <- [agent_a, agent_b] do
        {:ok, config} = SNMPCompiler.compile(nil, agent, actor: actor)
        refute Enum.any?(config["targets"], &(&1["host"] == third_hostname))
      end
    end

    @tag :integration
    test "explicit targets spelling one host in different case land on one agent",
         %{actor: actor, unique: unique} do
      upper_host = "Router-#{unique}"
      lower_host = String.downcase(upper_host)
      {agent_b, agent_a} = hash_ordered_agents("agent-casename-#{unique}", "host:" <> lower_host)

      {:ok, _device} =
        create_dedup_device(actor, %{
          uid: "sr:casename-#{unique}",
          name: upper_host,
          hostname: "casename-dev-#{unique}.example.com",
          ip: "192.0.2.238",
          agent_id: agent_a
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Case Name Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.casename_group:"unmatched-#{unique}")
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "CaseNameUpper#{unique}", upper_host, %{}, actor)
      explicit_target(profile, "CaseNameLower#{unique}", lower_host, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"host" => host}] = config_a["targets"]
      assert String.downcase(host) == lower_host
      assert config_b["targets"] == []
    end

    @tag :integration
    test "an explicit hostname owned at an address shares one agent with a query device polled there",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-crossgroup-a-#{unique}"
      agent_b = "agent-crossgroup-b-#{unique}"
      shared_host = "crossgroup-#{unique}.example.com"
      tag_val = "dedup-crossgroup-#{unique}"

      {:ok, _addressed} =
        create_dedup_device(actor, %{
          uid: shared_host,
          hostname: "crossgroup-other-#{unique}.example.com",
          ip: "192.0.2.236",
          agent_id: agent_a
        })

      {:ok, _named} =
        create_dedup_device(actor, %{
          uid: "sr:crossgroup-named-#{unique}",
          hostname: shared_host,
          agent_id: agent_b,
          tags: %{"crossgroup_group" => tag_val}
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Cross Group Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.crossgroup_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      target = explicit_target(profile, "CrossGroup#{unique}", shared_host, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"id" => id, "host" => ^shared_host}] = config_a["targets"]
      assert id == target.id
      assert config_b["targets"] == []
    end

    @tag :integration
    test "a query device an explicit address replaces follows it when an endpoint splits",
         %{actor: actor, unique: unique, template: template} do
      vendor_a = "Example Split Replace Vendor A #{unique}"
      vendor_b = "Example Split Replace Vendor B #{unique}"
      management_ip = "198.51.100.199"

      {agent_b, agent_a} =
        hash_ordered_agents("agent-splitrepl-#{unique}", "host:" <> management_ip)

      child_hostname = "splitrepl-child-#{unique}.example.com"
      tag_val = "dedup-splitrepl-#{unique}"

      secret_a = create_snmp_secret("Split Replace A #{unique}", "repl-a-community", actor)
      secret_b = create_snmp_secret("Split Replace B #{unique}", "repl-b-community", actor)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:splitrepl-#{unique}",
          hostname: "splitrepl-#{unique}.example.com",
          ip: management_ip,
          vendor_name: vendor_a
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:splitrepl-child-#{unique}",
          hostname: child_hostname,
          ip: "198.51.100.200",
          management_device_id: management.uid,
          agent_id: agent_b,
          vendor_name: vendor_b
        })

      {:ok, queried} =
        create_dedup_device(actor, %{
          uid: "sr:splitrepl-queried-#{unique}",
          hostname: "splitrepl-queried-#{unique}.example.com",
          ip: "198.51.100.201",
          management_device_id: management.uid,
          tags: %{"splitrepl_group" => tag_val}
        })

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: queried.uid, version: :v2c, community: "override-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      create_agent_snmp_rule!(actor, "Split Repl A rule #{unique}", agent_a, vendor_a, secret_a)
      create_agent_snmp_rule!(actor, "Split Repl B rule #{unique}", agent_b, vendor_b, secret_b)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Split Replace Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.splitrepl_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "SplitReplIp#{unique}", management_ip, %{}, actor)

      explicit_target(
        profile,
        "SplitReplZInline#{unique}",
        management_ip,
        %{community: "inline-community"},
        actor
      )

      explicit_target(profile, "SplitReplName#{unique}", child_hostname, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      polled_on_management_ip =
        for {agent, config} <- [{agent_a, config_a}, {agent_b, config_b}],
            target <- config["targets"],
            target["host"] == management_ip,
            do: {agent, target["community"]}

      assert [{^agent_a, community}] = polled_on_management_ip
      assert community in ["repl-a-community", "inline-community"]
      refute Enum.any?(config_a["targets"], &(&1["host"] == child_hostname))

      assert [%{"host" => ^child_hostname, "community" => "repl-b-community"}] =
               config_b["targets"]
    end

    @tag :integration
    test "a query device an explicit target replaces never cancels the explicit device's affinity",
         %{actor: actor, unique: unique, template: template} do
      management_ip = "192.0.2.85"
      tag_val = "dedup-replaced-#{unique}"

      {agent_b, agent_a} =
        hash_ordered_agents("agent-replaced-#{unique}", "host:" <> management_ip)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:replaced-mgmt-#{unique}",
          hostname: "replaced-mgmt-#{unique}.example.com",
          ip: management_ip,
          agent_id: agent_a
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:replaced-child-#{unique}",
          hostname: "replaced-child-#{unique}.example.com",
          ip: "198.51.100.161",
          management_device_id: management.uid,
          agent_id: agent_b,
          tags: %{"replaced_group" => tag_val}
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Replaced Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          target_query: ~s(in:devices tags.replaced_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      target = explicit_target(profile, "Replaced#{unique}", management_ip, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert Enum.map(config_a["targets"], & &1["id"]) == [target.id]
      assert config_b["targets"] == []
    end

    @tag :integration
    test "an endpoint goes to the agent that can compile every target on it",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-common-a-#{unique}"
      agent_b = "agent-common-b-#{unique}"
      management_vendor = "Example Common Mgmt Vendor #{unique}"
      child_vendor = "Example Common Child Vendor #{unique}"
      tag_val = "dedup-common-#{unique}"
      management_ip = "192.0.2.86"
      management_hostname = "common-mgmt-#{unique}.example.com"
      secret = create_snmp_secret("Common #{unique}", "common-community", actor)

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:common-mgmt-#{unique}",
          hostname: management_hostname,
          ip: management_ip,
          vendor_name: management_vendor
        })

      {:ok, _child} =
        create_dedup_device(actor, %{
          uid: "sr:common-child-#{unique}",
          hostname: "common-child-#{unique}.example.com",
          ip: "198.51.100.171",
          management_device_id: management.uid,
          agent_id: agent_b,
          vendor_name: child_vendor,
          tags: %{"common_group" => tag_val}
        })

      create_agent_snmp_rule!(actor, "Common mgmt #{unique}", agent_a, management_vendor, secret)
      create_agent_snmp_rule!(actor, "Common child a #{unique}", agent_a, child_vendor, secret)
      create_agent_snmp_rule!(actor, "Common child b #{unique}", agent_b, child_vendor, secret)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Common Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.common_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      explicit_target(profile, "Common#{unique}", management_hostname, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert MapSet.new(config_a["targets"], & &1["host"]) ==
               MapSet.new([management_hostname, management_ip])

      assert config_b["targets"] == []
    end

    @tag :integration
    test "a device whose targeting profile carries a credential keeps its affinity over an agent rule",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-devprofile-a-#{unique}"
      agent_b = "agent-devprofile-b-#{unique}"
      vendor = "Example DevProfile Vendor #{unique}"
      tag_val = "dedup-devprofile-#{unique}"
      secret = create_snmp_secret("DevProfile #{unique}", "rule-community", actor)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "devprofile-#{unique}.example.com",
          ip: "198.51.100.181",
          agent_id: agent_b,
          vendor_name: vendor,
          tags: %{"devprofile_group" => tag_val, "devprofile_device" => tag_val}
        })

      create_agent_snmp_rule!(actor, "DevProfile rule #{unique}", agent_a, vendor, secret)

      {:ok, polling} =
        create_dedup_profile(actor, %{
          name: "DevProfile Polling #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.devprofile_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(polling, actor)

      {:ok, _device_profile} =
        create_dedup_profile(actor, %{
          name: "DevProfile Device #{unique}",
          priority: 100,
          community: "device-profile-community",
          target_query: ~s(in:devices tags.devprofile_device:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert config_a["targets"] == []
      device_ip = device.ip

      assert [%{"host" => ^device_ip, "community" => "device-profile-community"}] =
               config_b["targets"]
    end

    @tag :integration
    test "an incomplete v3 profile credential leaves ownership to the agent whose rule polls the device",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-incomplete-a-#{unique}"
      agent_b = "agent-incomplete-b-#{unique}"
      vendor = "Example Incomplete Vendor #{unique}"
      tag_val = "dedup-incomplete-#{unique}"
      secret = create_snmp_secret("Incomplete #{unique}", "incomplete-rule-community", actor)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:incomplete-#{unique}",
          hostname: "incomplete-#{unique}.example.com",
          ip: "198.51.100.191",
          agent_id: agent_b,
          vendor_name: vendor,
          tags: %{"incomplete_group" => tag_val}
        })

      create_agent_snmp_rule!(actor, "Incomplete rule #{unique}", agent_a, vendor, secret)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Incomplete Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          version: :v3,
          community: nil,
          username: "incomplete-user",
          security_level: :auth_priv,
          priv_protocol: :aes,
          target_query: ~s(in:devices tags.incomplete_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      device_ip = device.ip

      assert [%{"host" => ^device_ip, "community" => "incomplete-rule-community"}] =
               config_a["targets"]

      assert config_b["targets"] == []
    end

    @tag :integration
    test "a v3 profile whose privacy password is inferred keeps the device's affinity over an agent rule",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-inferred-a-#{unique}"
      agent_b = "agent-inferred-b-#{unique}"
      vendor = "Example Inferred Vendor #{unique}"
      tag_val = "dedup-inferred-#{unique}"
      secret = create_snmp_secret("Inferred #{unique}", "inferred-rule-community", actor)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:inferred-#{unique}",
          hostname: "inferred-#{unique}.example.com",
          ip: "198.51.100.193",
          agent_id: agent_b,
          vendor_name: vendor,
          tags: %{"inferred_group" => tag_val}
        })

      create_agent_snmp_rule!(actor, "Inferred rule #{unique}", agent_a, vendor, secret)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Inferred Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          version: :v3,
          community: nil,
          username: "inferred-user",
          security_level: :auth_priv,
          auth_protocol: :sha256,
          auth_password: "inferred-auth-secret",
          priv_protocol: :aes,
          target_query: ~s(in:devices tags.inferred_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert config_a["targets"] == []
      assert Enum.map(config_b["targets"], & &1["host"]) == [device.ip]
    end

    @tag :integration
    test "an incomplete explicit target credential keeps the profile's out of the owner choice",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-partialtarget-a-#{unique}"
      agent_b = "agent-partialtarget-b-#{unique}"
      vendor = "Example Partial Target Vendor #{unique}"
      secret = create_snmp_secret("Partial target #{unique}", "partial-rule-community", actor)

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:partialtarget-#{unique}",
          hostname: "partialtarget-#{unique}.example.com",
          ip: "198.51.100.194",
          agent_id: agent_b,
          vendor_name: vendor
        })

      create_agent_snmp_rule!(actor, "Partial target rule #{unique}", agent_a, vendor, secret)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Partial Target Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: "partial-profile-community",
          target_query: ~s(in:devices tags.partialtarget_group:"unmatched-#{unique}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      target =
        explicit_target(
          profile,
          "PartialTarget#{unique}",
          device.ip,
          %{version: :v3, username: "partial-user", security_level: :auth_priv},
          actor
        )

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"id" => id, "community" => "partial-rule-community"}] = config_a["targets"]
      assert id == target.id
      assert config_b["targets"] == []
    end

    @tag :integration
    test "disabled external provider fallback does not block a working agent-scoped rule",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-extfallback-a-#{unique}"
      agent_b = "agent-extfallback-b-#{unique}"
      vendor = "Example External Fallback Vendor #{unique}"

      working_secret =
        create_snmp_secret("Working rule #{unique}", "extfallback-community", actor)

      {:ok, disabled_provider} =
        CredentialSecretProvider.create_provider(
          %{
            name: "disabled-ext-snmp-#{unique}",
            provider_type: :vault,
            resolution_locations: [:control_plane]
          },
          actor: actor
        )

      {:ok, disabled_secret} =
        NetworkCredentialSecret.create_secret(
          %{
            name: "Disabled External SNMP #{unique}",
            provider: "snmp",
            credential_kind: :snmp,
            source_type: :external_reference,
            secret_provider_id: disabled_provider.id,
            external_secret_ref: "secret/data/snmp/disabled-#{unique}",
            resolution_location: :control_plane
          },
          actor: actor
        )

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:extfallback-#{unique}",
          hostname: "extfallback-#{unique}.example.com",
          ip: "198.51.100.195",
          agent_id: agent_b,
          vendor_name: vendor
        })

      create_agent_snmp_rule!(
        actor,
        "Working extfallback rule #{unique}",
        agent_a,
        vendor,
        working_secret
      )

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "External Fallback Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          credential_secret_id: disabled_secret.id,
          target_query: ~s(in:devices uid:"#{device.uid}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"id" => id, "community" => "extfallback-community"}] = config_a["targets"]
      assert id == device.uid
      assert config_b["targets"] == []
    end

    @tag :integration
    test "an unusable higher-priority agent rule blocks that agent despite its lower-priority usable rule",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-shadowrule-a-#{unique}"
      agent_b = "agent-shadowrule-b-#{unique}"
      vendor = "Example Shadow Rule Vendor #{unique}"

      working_a = create_snmp_secret("Shadow rule A #{unique}", "shadow-a-community", actor)
      working_b = create_snmp_secret("Shadow rule B #{unique}", "shadow-b-community", actor)

      {:ok, provider} =
        CredentialSecretProvider.create_provider(
          %{
            name: "shadow-ext-snmp-#{unique}",
            provider_type: :vault,
            resolution_locations: [:control_plane]
          },
          actor: actor
        )

      {:ok, external_secret} =
        NetworkCredentialSecret.create_secret(
          %{
            name: "Shadow External SNMP #{unique}",
            provider: "snmp",
            credential_kind: :snmp,
            source_type: :external_reference,
            secret_provider_id: provider.id,
            external_secret_ref: "secret/data/snmp/shadow-#{unique}",
            resolution_location: :control_plane
          },
          actor: actor
        )

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:shadowrule-#{unique}",
          hostname: "shadowrule-#{unique}.example.com",
          ip: "198.51.100.196",
          agent_id: agent_b,
          vendor_name: vendor
        })

      create_agent_snmp_rule!(actor, "Shadow A #{unique}", agent_a, vendor, working_a)

      create_agent_snmp_rule!(
        actor,
        "Shadow B external #{unique}",
        agent_b,
        vendor,
        external_secret,
        %{priority: 10}
      )

      create_agent_snmp_rule!(actor, "Shadow B working #{unique}", agent_b, vendor, working_b, %{
        priority: 20
      })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Shadow Rule Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices uid:"#{device.uid}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      assert [%{"id" => id, "community" => "shadow-a-community"}] = config_a["targets"]
      assert id == device.uid
      assert config_b["targets"] == []
    end

    @tag :integration
    test "an explicit hostname replaces a query target only where the merged config does",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-mixedcase-a-#{unique}"
      agent_b = "agent-mixedcase-b-#{unique}"
      tag_val = "dedup-mixedcase-#{unique}"
      management_hostname = "MixedCase-Mgmt-#{unique}.Example.com"

      {:ok, management} =
        create_dedup_device(actor, %{
          uid: "sr:mixedcase-mgmt-#{unique}",
          hostname: management_hostname,
          agent_id: agent_a
        })

      {:ok, child} =
        create_dedup_device(actor, %{
          uid: "sr:mixedcase-child-#{unique}",
          hostname: "mixedcase-child-#{unique}.example.com",
          ip: "198.51.100.201",
          management_device_id: management.uid,
          tags: %{"mixedcase_group" => tag_val}
        })

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: child.uid, version: :v2c, community: "mixedcase-child-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "MixedCase Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.mixedcase_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      target =
        explicit_target(
          profile,
          "MixedCase#{unique}",
          String.downcase(management_hostname),
          %{community: "mixedcase-target-community"},
          actor
        )

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      polled = for config <- [config_a, config_b], compiled <- config["targets"], do: compiled

      assert [%{"id" => id, "community" => "mixedcase-target-community"}] = polled
      assert id == target.id
    end

    @tag :integration
    test "an explicit address held in two partitions takes the compiling partition's device",
         %{actor: actor, unique: unique, template: template} do
      agent_a = "agent-partition-a-#{unique}"
      agent_b = "agent-partition-b-#{unique}"
      shared_ip = "192.0.2.87"
      compiling = "partition-mp-#{unique}"

      {:ok, other} =
        create_dedup_device(actor, %{
          uid: "sr:mp-#{unique}-0",
          hostname: "mp-other-#{unique}.example.com",
          ip: shared_ip,
          partition: "partition-other-#{unique}",
          agent_id: agent_a
        })

      {:ok, own} =
        create_dedup_device(actor, %{
          uid: "sr:mp-#{unique}-1",
          hostname: "mp-own-#{unique}.example.com",
          ip: shared_ip,
          partition: compiling,
          agent_id: agent_b
        })

      for {device, community} <- [{other, "mp-other-override"}, {own, "mp-own-override"}] do
        DeviceSNMPCredential
        |> Ash.Changeset.for_create(
          :create,
          %{device_id: device.uid, version: :v2c, community: community},
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Partition Pinned #{unique}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.mp_group:"unmatched-#{unique}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)
      target = explicit_target(profile, "Partition#{unique}", shared_ip, %{}, actor)

      {:ok, config_a} = SNMPCompiler.compile(compiling, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(compiling, agent_b, actor: actor)

      assert config_a["targets"] == []
      assert [%{"id" => id, "community" => "mp-own-override"}] = config_b["targets"]
      assert id == target.id
    end

    @tag :integration
    test "an agentless compile of a pinned profile reads no more than an unpinned one",
         %{actor: actor, unique: unique, template: template} do
      tag_val = "dedup-agentless-#{unique}"

      {:ok, _device} =
        create_dedup_device(actor, %{
          uid: "sr:agentless-#{unique}",
          hostname: "agentless-#{unique}.example.com",
          ip: "198.51.100.92",
          tags: %{"agentless_group" => tag_val}
        })

      attrs = %{
        target_query: ~s(in:devices tags.agentless_group:"#{tag_val}"),
        oid_template_ids: [template.id]
      }

      {:ok, unpinned} =
        create_dedup_profile(actor, Map.put(attrs, :name, "Agentless Open #{unique}"))

      {:ok, pinned} =
        create_dedup_profile(
          actor,
          Map.merge(attrs, %{
            name: "Agentless Pinned #{unique}",
            agent_ids: ["agent-agentless-a-#{unique}", "agent-agentless-b-#{unique}"]
          })
        )

      {unpinned_queries, {:ok, unpinned_config}} =
        counting_queries(fn -> SNMPCompiler.compile_profile(unpinned, actor) end)

      {pinned_queries, {:ok, pinned_config}} =
        counting_queries(fn -> SNMPCompiler.compile_profile(pinned, actor) end)

      assert Enum.map(pinned_config["targets"], & &1["host"]) ==
               Enum.map(unpinned_config["targets"], & &1["host"])

      assert pinned_queries <= unpinned_queries
    end

    defp create_dedup_device(actor, attrs) do
      now = DateTime.utc_now()

      Device
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(%{created_time: now, modified_time: now}, attrs),
        actor: actor
      )
      |> Ash.create(actor: actor)
    end

    defp create_dedup_profile(actor, attrs) do
      SNMPProfile
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            version: :v2c,
            community: "public"
          },
          attrs
        ),
        actor: actor
      )
      |> Ash.create(actor: actor)
    end

    defp create_agent_snmp_rule!(actor, name, agent_id, vendor, secret, attrs \\ %{}) do
      NetworkCredentialRule
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            name: name,
            provider: "snmp",
            auth_method: :community,
            purpose: "snmp_monitoring",
            target_query: ~s(in:devices vendor_name:"#{vendor}"),
            scope_type: :agent,
            scope_value: agent_id,
            secret_id: secret.id
          },
          attrs
        ),
        actor: actor
      )
      |> Ash.create!(actor: actor)
    end

    defp assert_rule_owner_for_mixed_case_host(
           actor,
           label,
           template,
           polled_host,
           device_attrs,
           alias_value \\ nil
         ) do
      {agent_b, agent_a} =
        hash_ordered_agents("agent-#{label}", "host:" <> String.downcase(polled_host))

      vendor = "Example Mixed Case Vendor #{label}"
      tag_val = "dedup-#{label}"
      secret = create_snmp_secret("Mixed Case #{label}", "#{label}-community", actor)

      {:ok, device} =
        create_dedup_device(
          actor,
          Map.merge(
            %{
              uid: "sr:#{label}",
              hostname: "#{label}.example.com",
              vendor_name: vendor,
              tags: %{"mixedcase_group" => tag_val}
            },
            device_attrs
          )
        )

      if alias_value do
        {:ok, alias_state} =
          DeviceAliasState.create_detected(
            %{
              device_id: device.uid,
              partition: "default",
              alias_type: :ip,
              alias_value: alias_value,
              metadata: %{}
            },
            actor: actor
          )

        {:ok, _confirmed} =
          DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)
      end

      create_agent_snmp_rule!(actor, "Mixed Case rule #{label}", agent_a, vendor, secret)

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Mixed Case Pinned #{label}",
          agent_ids: [agent_a, agent_b],
          community: nil,
          target_query: ~s(in:devices tags.mixedcase_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      {:ok, config_a} = SNMPCompiler.compile(nil, agent_a, actor: actor)
      {:ok, config_b} = SNMPCompiler.compile(nil, agent_b, actor: actor)

      community = "#{label}-community"
      assert [%{"host" => ^polled_host, "community" => ^community}] = config_a["targets"]
      assert config_b["targets"] == []
    end

    defp hash_ordered_agents(prefix, key) do
      pool = Enum.sort(["#{prefix}-x", "#{prefix}-y"])
      winner = SNMPCompiler.target_owner_agent(key, nil, pool)
      {winner, hd(pool -- [winner])}
    end

    defp register_online_agent_session!(partition, agent_id, capabilities \\ ["snmp"]) do
      name =
        ProcessRegistry.via({:agent_control, partition, agent_id, node()}, %{
          agent_id: agent_id,
          partition_id: partition,
          gateway_node: node(),
          capabilities: capabilities,
          connected_at: DateTime.utc_now()
        })

      registered_pid =
        start_supervised!(%{
          id: {:snmp_dedup_via_session, partition, agent_id},
          start: {Agent, :start_link, [fn -> :ok end, [name: name]]}
        })

      _ = :sys.get_state(ProcessRegistry.registry_name())
      registered_pid
    end
  end

  describe "sanitize_target_names/1" do
    # The agent admits only [A-Za-z0-9_-]. Device names in this fleet are
    # FQDNs, so without this every ClearPass node compiled to an invalid target
    # - and because ValidateForAgent used to reject the whole config on the
    # first bad target, one such device disabled SNMP for every other profile
    # on that agent.
    test "replaces characters the agent rejects" do
      [target] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "clearpass.example.test"}
        ])

      assert target["name"] == "clearpass_example_test"
    end

    test "accepts a name that is already valid, unchanged" do
      [target] =
        SNMPCompiler.sanitize_target_names([%{"id" => "sr:device:1", "name" => "edge-wlc_01"}])

      assert target["name"] == "edge-wlc_01"
    end

    # The fallback triggers on a name with no alphanumeric character, not only
    # on an empty one: "..." scrubs to "___", which the agent accepts but which
    # identifies nothing, and every such device scrubs to the same string.
    test "falls back to the id, then to a literal, when the name says nothing" do
      [from_id, from_literal] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "..."},
          %{"id" => nil, "name" => nil}
        ])

      assert from_id["name"] == "sr_device_1"
      assert from_literal["name"] == "target"
    end

    # Sanitizing is many-to-one: `node.one` and `node_one` both become
    # `node_one`. The agent keys collectors, aggregators, and status by target
    # name, so a collision silently drops one device's polling rather than
    # erroring. (`node-one` would NOT collide - hyphens are already valid.)
    test "disambiguates names that collide only after sanitizing" do
      [first, second] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "node.one"},
          %{"id" => "sr:device:2", "name" => "node_one"}
        ])

      assert first["name"] == "node_one"
      assert second["name"] != first["name"]
      assert String.starts_with?(second["name"], "node_one_")
    end

    test "leaves a name that only looks like a collision alone" do
      names =
        [
          %{"id" => "sr:device:1", "name" => "node.one"},
          %{"id" => "sr:device:2", "name" => "node-one"}
        ]
        |> SNMPCompiler.sanitize_target_names()
        |> Enum.map(& &1["name"])

      assert names == ["node_one", "node-one"]
    end

    # A positional suffix would shift whenever the device set changed, renaming
    # a target that did not change. The suffix is derived from the device uid so
    # it is stable across compiles.
    test "the disambiguating suffix is stable and derived from the device" do
      targets = [
        %{"id" => "sr:device:1", "name" => "node.one"},
        %{"id" => "sr:device:2", "name" => "node_one"}
      ]

      assert SNMPCompiler.sanitize_target_names(targets) ==
               SNMPCompiler.sanitize_target_names(targets)

      [_first, second] = SNMPCompiler.sanitize_target_names(targets)

      [_first_again, second_with_extra] =
        SNMPCompiler.sanitize_target_names(targets)

      assert second["name"] == second_with_extra["name"]
    end

    test "never exceeds the length the agent accepts" do
      long = String.duplicate("a.", 200)

      [target] =
        SNMPCompiler.sanitize_target_names([%{"id" => "sr:device:1", "name" => long}])

      assert String.length(target["name"]) <= 128
    end

    test "keeps a long name under the cap after disambiguating" do
      long = String.duplicate("a.", 200)

      names =
        [
          %{"id" => "sr:device:1", "name" => long},
          %{"id" => "sr:device:2", "name" => long}
        ]
        |> SNMPCompiler.sanitize_target_names()
        |> Enum.map(& &1["name"])

      assert Enum.all?(names, &(String.length(&1) <= 128))
      assert length(Enum.uniq(names)) == 2
    end
  end

  describe "a read that fails during compile" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      ConfigServer.invalidate(:snmp)
      actor = SystemActor.system(:test)
      {:ok, actor: actor}
    end

    @tag :integration
    test "a failed device read fails the target query instead of matching nothing", %{
      actor: actor
    } do
      Repo.query!("ALTER TABLE platform.ocsf_devices RENAME TO _ocsf_devices_hidden")

      try do
        assert {:error, {:target_query_failed, _}} =
                 SNMPCompiler.reduce_target_pages("in:devices", actor, [], &collect_page/2)
      after
        Repo.query!("ALTER TABLE platform._ocsf_devices_hidden RENAME TO ocsf_devices")
      end
    end

    @tag :integration
    test "a failed device read during compile returns an error, not a disabled config", %{
      actor: actor
    } do
      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")
      _profile = create_default_profile(actor, agent_ids: [])

      Repo.query!("ALTER TABLE platform.ocsf_devices RENAME TO _ocsf_devices_hidden")

      try do
        assert {:error, _} = SNMPCompiler.compile("default", nil, actor: actor)
      after
        Repo.query!("ALTER TABLE platform._ocsf_devices_hidden RENAME TO ocsf_devices")
      end
    end

    @tag :integration
    test "a failed read is not cached, so the previous config survives", %{actor: actor} do
      agent_id = "agent-#{System.unique_integer([:positive])}"
      unique = System.unique_integer([:positive])
      hostname = "snmp-read-failure-#{unique}"
      device_ip = "10.20.#{rem(unique, 250) + 1}.#{rem(div(unique, 250), 250) + 1}"

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: hostname,
          ip: device_ip,
          discovery_sources: ["mapper"]
        })
        |> Ash.create(actor: actor)

      {:ok, template} =
        SNMPOIDTemplate
        |> Ash.Changeset.for_create(:create, %{
          name: "Read Failure Template #{unique}",
          vendor: "custom",
          category: "interface",
          oids: [
            %{
              oid: ".1.3.6.1.2.1.2.2.1.10.1",
              name: "ifInOctets",
              data_type: "counter",
              scale: 1.0,
              delta: true
            }
          ]
        })
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(:create, %{
          name: "Read Failure Profile #{unique}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices hostname:"#{hostname}"),
          oid_template_ids: [template.id],
          version: :v2c,
          community: "public"
        })
        |> Ash.create(actor: actor)

      {:ok, _profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      get_opts = [actor: actor, agent_id: agent_id]

      # First fetch compiles and caches the real config (with the device target).
      {:ok, good_entry} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^device_ip}] = good_entry.config["targets"]

      # Break the device read and force a recompile.
      ConfigServer.invalidate(:snmp)
      Repo.query!("ALTER TABLE platform.ocsf_devices RENAME TO _ocsf_devices_hidden")

      try do
        # The failed read must fail the compile, not cache an empty config.
        assert {:error, _} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      after
        Repo.query!("ALTER TABLE platform._ocsf_devices_hidden RENAME TO ocsf_devices")
      end

      # After the read recovers, the cache must not hold the failed empty config.
      {:ok, recovered} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^device_ip}] = recovered.config["targets"]
    end

    @tag :integration
    test "a filter value that cannot be cast matches no device rather than failing", %{
      actor: actor
    } do
      assert {:ok, []} =
               SNMPCompiler.reduce_target_pages(
                 "in:devices type_id:abc",
                 actor,
                 [],
                 &collect_page/2
               )
    end

    @tag :integration
    test "an interface filter value that cannot be cast compiles a profile with no query targets",
         %{actor: actor} do
      unique = System.unique_integer([:positive])
      {:ok, template} = create_read_failure_template("Uncastable Interface #{unique}", actor)

      profile =
        SNMPProfile
        |> Ash.Changeset.for_create(:create, %{
          name: "Uncastable Interface #{unique}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: "in:interfaces if_speed:abc",
          oid_template_ids: [template.id],
          version: :v2c,
          community: "public"
        })
        |> Ash.create!(actor: actor)

      assert {:ok, %{"targets" => []}} = SNMPCompiler.compile_profile(profile, actor)
    end

    @tag :integration
    test "a failed device credential read fails the compile instead of an empty target list", %{
      actor: actor
    } do
      agent_id = "agent-#{System.unique_integer([:positive])}"
      unique = System.unique_integer([:positive])
      hostname = "snmp-credential-read-failure-#{unique}"
      device_ip = "10.30.#{rem(unique, 250) + 1}.#{rem(div(unique, 250), 250) + 1}"

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: hostname,
          ip: device_ip,
          discovery_sources: ["mapper"]
        })
        |> Ash.create(actor: actor)

      {:ok, template} = create_read_failure_template("Credential Read Failure #{unique}", actor)
      {:ok, profile} = create_targeting_profile(hostname, template, actor)
      set_profile_as_default(profile, actor)

      get_opts = [actor: actor, agent_id: agent_id]

      # First fetch compiles and caches the real config (with the device target).
      {:ok, good_entry} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^device_ip}] = good_entry.config["targets"]

      # Break the credential read and force a recompile.
      ConfigServer.invalidate(:snmp)

      Repo.query!(
        "ALTER TABLE platform.device_snmp_credentials RENAME TO _device_snmp_credentials_hidden"
      )

      try do
        # The failed credential read must fail the compile, not skip every
        # device and cache an empty target list.
        assert {:error, _} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      after
        Repo.query!(
          "ALTER TABLE platform._device_snmp_credentials_hidden RENAME TO device_snmp_credentials"
        )
      end

      # After the read recovers, the cache must not hold the failed empty config.
      {:ok, recovered} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^device_ip}] = recovered.config["targets"]
    end

    @tag :integration
    test "a failed IP alias read fails the compile instead of polling the canonical host", %{
      actor: actor
    } do
      agent_id = "agent-#{System.unique_integer([:positive])}"
      unique = System.unique_integer([:positive])
      hostname = "snmp-alias-read-failure-#{unique}"
      # A public canonical address is what makes the compiler consult the
      # alias state before settling on the canonical host.
      device_ip = "203.0.113.#{rem(unique, 250) + 1}"

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: hostname,
          ip: device_ip,
          discovery_sources: ["mapper"]
        })
        |> Ash.create(actor: actor)

      {:ok, template} = create_read_failure_template("Alias Read Failure #{unique}", actor)
      {:ok, profile} = create_targeting_profile(hostname, template, actor)
      set_profile_as_default(profile, actor)

      Repo.query!(
        "ALTER TABLE platform.device_alias_states RENAME TO _device_alias_states_hidden"
      )

      try do
        # The failed alias read must fail the compile, not fall back to the
        # canonical host and cache a possibly-unreachable target.
        assert {:error, _} =
                 SNMPCompiler.compile("default", agent_id,
                   actor: actor,
                   device_uid: nil
                 )
      after
        Repo.query!(
          "ALTER TABLE platform._device_alias_states_hidden RENAME TO device_alias_states"
        )
      end

      # A readable alias state still compiles the canonical-host target
      # (zero rows is a valid empty alias read).
      assert {:ok, config} =
               SNMPCompiler.compile("default", agent_id, actor: actor, device_uid: nil)

      assert [%{"host" => ^device_ip}] = config["targets"]
    end

    @tag :integration
    test "a failed broker secret read is not cached, so the previous config survives", %{
      actor: actor
    } do
      agent_id = "agent-#{System.unique_integer([:positive])}"
      unique = System.unique_integer([:positive])
      host = "192.0.2.#{rem(unique, 250) + 1}"

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Broker outage #{unique}",
            provider: "snmp",
            credential_kind: :opaque,
            secret_payload: "broker-public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Broker outage profile #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            target_query: ~s(in:devices hostname:"missing-#{unique}"),
            version: :v2c
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} = set_profile_as_default(profile, actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "BrokeredRouter#{unique}",
            host: host,
            port: 161,
            version: :v2c,
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      get_opts = [actor: actor, agent_id: agent_id]

      {:ok, good_entry} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^host, "community" => "broker-public"}] = good_entry.config["targets"]

      ConfigServer.invalidate(:snmp)

      Repo.query!(
        "ALTER TABLE platform.network_credential_secrets RENAME TO _network_credential_secrets_hidden"
      )

      try do
        assert {:error, _} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      after
        Repo.query!(
          "ALTER TABLE platform._network_credential_secrets_hidden RENAME TO network_credential_secrets"
        )
      end

      {:ok, recovered} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^host, "community" => "broker-public"}] = recovered.config["targets"]
    end

    @tag :integration
    test "a failed device override read does not fall through to the target's own community",
         %{actor: actor} do
      unique = System.unique_integer([:positive])
      host = "198.51.100.#{rem(unique, 200) + 1}"
      device_uid = "sr:" <> Ecto.UUID.generate()

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: "broker-host-#{unique}",
            ip: host,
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
            name: "Host override #{unique}",
            provider: "snmp",
            credential_kind: :opaque,
            secret_payload: "override-secret"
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
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Host override profile #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            target_query: ~s(in:devices hostname:"missing-host-#{unique}"),
            version: :v2c
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} = set_profile_as_default(profile, actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "LocalRouter#{unique}",
            host: host,
            port: 161,
            version: :v2c,
            community: "target-local"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, %{"targets" => [%{"community" => "override-secret"}]}} =
               SNMPCompiler.compile("default", nil, actor: actor)

      Repo.query!(
        "ALTER TABLE platform.network_credential_secrets RENAME TO _network_credential_secrets_hidden"
      )

      try do
        assert {:error, {:credential_resolution_failed, _}} =
                 SNMPCompiler.compile("default", nil, actor: actor)
      after
        Repo.query!(
          "ALTER TABLE platform._network_credential_secrets_hidden RENAME TO network_credential_secrets"
        )
      end

      assert {:ok, %{"targets" => [%{"community" => "override-secret"}]}} =
               SNMPCompiler.compile("default", nil, actor: actor)
    end

    @tag :integration
    test "a zero-row target query still yields a valid empty result", %{actor: actor} do
      missing = "definitely-no-such-host-#{System.unique_integer([:positive])}"

      assert {:ok, []} =
               SNMPCompiler.reduce_target_pages(
                 ~s(in:devices hostname:"#{missing}"),
                 actor,
                 [],
                 &collect_page/2
               )
    end
  end

  describe "a target query matching more devices than one page" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      {:ok, actor: SystemActor.system(:test)}
    end

    # Each fixture device carries a metadata map far larger than the columns a
    # target needs. Holding every matched device as a whole record needs several
    # times this cap; reading a page of target columns at a time does not grow
    # with the device count or with what else the records carry.
    @tag :integration
    @tag timeout: 300_000
    test "compiles inside the invalidation worker's heap cap", %{actor: actor} do
      parent = self()
      device_count = 520
      gateway_id = "gw-heap-#{System.unique_integer([:positive])}"
      metadata = Map.new(1..2_500, &{"attr_#{&1}", &1})

      for index <- 1..device_count do
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "heap-#{index}.example.com",
          ip: ServiceRadar.TestSupport.unique_device_ip(),
          gateway_id: gateway_id,
          partition: "default",
          metadata: metadata
        })
        |> Ash.create!(actor: actor)
      end

      {:ok, template} = create_read_failure_template("Heap Cap #{gateway_id}", actor)

      profile =
        SNMPProfile
        |> Ash.Changeset.for_create(:create, %{
          name: "Heap Cap #{gateway_id}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices gateway_id:"#{gateway_id}"),
          oid_template_ids: [template.id],
          version: :v2c,
          community: "public"
        })
        |> Ash.create!(actor: actor)

      handler = "snmp-heap-cap-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        ConfigInvalidator.telemetry_event(),
        fn _event, _measurements, metadata, pid -> send(pid, {:invalidation, metadata}) end,
        parent
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      task_supervisor = Module.concat(__MODULE__, "HeapCapTasks")
      server = Module.concat(__MODULE__, "HeapCapInvalidator")
      start_supervised!({Task.Supervisor, name: task_supervisor})

      start_supervised!(
        {ConfigInvalidator,
         name: server,
         task_supervisor: task_supervisor,
         max_heap_words: 2_000_000,
         cache: fn _type -> :ok end,
         schedule: fn message, _delay -> send(parent, {:timer, message}) end,
         push: fn _type, _scope ->
           {:ok, config} = SNMPCompiler.compile_profile(profile, actor)
           send(parent, {:compiled_targets, length(config["targets"])})
         end}
      )

      assert ConfigInvalidator.request(server, :snmp) == :ok
      assert_receive {:timer, fire}
      send(server, fire)

      assert_receive {:invalidation, %{config_type: :snmp, status: status}}, 240_000
      assert status == :ok
      assert_received {:compiled_targets, ^device_count}
    end
  end

  describe "per-page lookups" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      {:ok, actor: SystemActor.system(:test)}
    end

    # Polling hosts and credentials are read for a whole page, so compiling 200
    # devices issues exactly the queries compiling 10 does. Resolving them one
    # device at a time costs several queries more for every device added.
    @tag :integration
    @tag timeout: 300_000
    test "a page costs the same queries whatever number of devices it holds", %{actor: actor} do
      gateway_id = "gw-batch-#{System.unique_integer([:positive])}"
      profile = create_gateway_profile(gateway_id, actor)

      parent = create_gateway_device(actor, "gw-other-#{gateway_id}")
      managed = create_gateway_device(actor, gateway_id, %{management_device_id: parent.uid})
      overridden = create_gateway_device(actor, gateway_id)

      # An alias is only preferred over a public canonical address.
      public_ip = "198.51.100.#{rem(System.unique_integer([:positive]), 200) + 1}"
      aliased = create_gateway_device(actor, gateway_id, %{ip: public_ip})
      plain = for _index <- 4..10, do: create_gateway_device(actor, gateway_id)

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: overridden.uid, version: :v2c, community: "override-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: aliased.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: "10.20.30.40",
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _confirmed} =
        DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)

      {small_queries, {:ok, small}} =
        counting_queries(fn -> SNMPCompiler.compile_profile(profile, actor) end)

      first_ten = [managed, overridden, aliased | plain]
      assert target_ids(small) == MapSet.new(first_ten, & &1.uid)

      by_id = Map.new(small["targets"], &{&1["id"], &1})
      assert by_id[managed.uid]["host"] == parent.ip
      assert by_id[overridden.uid]["community"] == "override-community"
      assert by_id[aliased.uid]["host"] == "10.20.30.40"
      assert by_id[hd(plain).uid]["host"] == hd(plain).ip
      assert by_id[hd(plain).uid]["community"] == "public"

      more =
        for _index <- 11..200, do: create_gateway_device(actor, gateway_id)

      {large_queries, {:ok, large}} =
        counting_queries(fn -> SNMPCompiler.compile_profile(profile, actor) end)

      assert target_ids(large) == MapSet.new(first_ten ++ more, & &1.uid)

      assert large_queries == small_queries,
             "compiling 200 devices took #{large_queries} queries, compiling 10 took #{small_queries}"
    end

    # One compile is one resolution pass. Each brokered secret it resolves is
    # audited once for the pass, with the number of devices it was resolved for;
    # a resolution made on its own still writes its own row.
    @tag :integration
    @tag timeout: 300_000
    test "a compile audits each brokered secret once, with its device count", %{actor: actor} do
      unique = System.unique_integer([:positive])
      gateway_id = "gw-broker-#{unique}"
      agent_id = "agent-broker-#{unique}"
      vendor = "Example Rule Vendor #{unique}"

      rule_secret = create_snmp_secret("Rule #{unique}", "rule-community", actor)
      profile_secret = create_snmp_secret("Profile #{unique}", "profile-community", actor)

      {:ok, template} = create_read_failure_template("Template #{gateway_id}", actor)

      profile =
        SNMPProfile
        |> Ash.Changeset.for_create(:create, %{
          name: "Profile #{gateway_id}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices gateway_id:"#{gateway_id}"),
          oid_template_ids: [template.id],
          version: :v2c,
          credential_secret_id: profile_secret.id
        })
        |> Ash.create!(actor: actor)

      rule =
        NetworkCredentialRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Batch rule #{unique}",
            provider: "snmp",
            auth_method: :community,
            purpose: "snmp_monitoring",
            target_query: ~s(in:devices vendor_name:"#{vendor}"),
            scope_type: :agent,
            scope_value: agent_id,
            secret_id: rule_secret.id
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      ruled =
        for _index <- 1..120 do
          create_gateway_device(actor, gateway_id, %{vendor_name: vendor})
        end

      unruled = for _index <- 121..200, do: create_gateway_device(actor, gateway_id)

      {queries, {:ok, config}} =
        counting_queries(fn ->
          SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
        end)

      by_id = Map.new(config["targets"], &{&1["id"], &1["community"]})
      assert map_size(by_id) == 200
      assert Enum.all?(ruled, &(by_id[&1.uid] == "rule-community"))
      assert Enum.all?(unruled, &(by_id[&1.uid] == "profile-community"))

      assert [rule_audit] = resolution_audits(rule_secret, actor)
      assert rule_audit.outcome == :success
      assert rule_audit.consumer_id == "credential_rule:#{rule.id}"
      assert rule_audit.target_id == rule.id
      assert rule_audit.agent_id == agent_id
      assert rule_audit.metadata["resolution_count"] == 120

      assert [profile_audit] = resolution_audits(profile_secret, actor)
      assert profile_audit.outcome == :success
      assert profile_audit.consumer_id == "snmp_profile:#{profile.id}"
      assert profile_audit.target_kind == "device_set"
      assert profile_audit.target_id == profile_audit.metadata["device_set_sha256"]
      assert profile_audit.metadata["resolution_count"] == 80
      assert profile_audit.metadata["run_id"] == rule_audit.metadata["run_id"]

      sorted = unruled |> Enum.map(& &1.uid) |> Enum.sort()
      assert profile_audit.metadata["first_device_uid"] == hd(sorted)
      assert profile_audit.metadata["last_device_uid"] == List.last(sorted)

      # Measured 17: the reads of one page plus one audit and one version insert.
      assert queries <= 20,
             "compiling 200 devices behind two brokered secrets took #{queries} queries"

      assert {:ok, %{credential: %{community: "profile-community"}}} =
               CredentialResolver.resolve_for_device(hd(unruled).uid, actor)

      assert [single_audit] =
               profile_secret
               |> resolution_audits(actor)
               |> Enum.reject(&(&1.id == profile_audit.id))

      assert single_audit.target_kind == "device"
      assert single_audit.target_id == hd(unruled).uid
      refute Map.has_key?(single_audit.metadata, "resolution_count")
    end

    # Interface queries select devices through their interfaces. Every selected
    # device is delivered, past the page size, once each, and without the
    # devices marked inactive; the reads are per page, not per device.
    @tag :integration
    @tag timeout: 300_000
    test "an interface query delivers every in-service device past one page", %{actor: actor} do
      unique = System.unique_integer([:positive])
      gateway_id = "gw-interfaces-#{unique}"
      if_name = "uplink-#{unique}"

      devices =
        for _index <- 1..260 do
          device = create_gateway_device(actor, gateway_id)
          create_interface(actor, device, "ifindex:1", if_name)
          device
        end

      create_interface(actor, hd(devices), "ifindex:2", if_name)

      inactive = create_gateway_device(actor, gateway_id)
      create_interface(actor, inactive, "ifindex:1", if_name)
      {:ok, _inactive} = Device.mark_inactive(inactive, actor: actor)

      unmatched = create_gateway_device(actor, gateway_id)
      create_interface(actor, unmatched, "ifindex:1", "other-#{unique}")

      {queries, {:ok, pages}} =
        counting_queries(fn ->
          SNMPCompiler.reduce_target_pages(
            ~s(in:interfaces if_name:"#{if_name}"),
            actor,
            [],
            &{:cont, [&1 | &2]}
          )
        end)

      delivered = pages |> Enum.reverse() |> List.flatten() |> Enum.map(& &1.uid)

      assert length(delivered) == 260,
             "delivered #{length(delivered)} devices in #{length(pages)} pages"

      assert MapSet.new(delivered) == MapSet.new(devices, & &1.uid)
      assert length(pages) == 2

      # Two pages, each one interface read and one device read.
      assert queries == 4,
             "an interface query matching 261 devices took #{queries} queries"
    end
  end

  describe "target limit per profile" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      agent_id = "agent-limit-#{unique}"

      PipelineSetting
      |> Ash.Changeset.for_create(
        :upsert,
        %{scope: :agent, scope_key: agent_id, snmp_max_targets: 3},
        actor: actor
      )
      |> Ash.create!()

      handler = "snmp-target-limit-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :target_limit_exceeded],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:target_limit_exceeded, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, actor: actor, agent_id: agent_id, gateway_id: "gw-limit-#{unique}"}
    end

    @tag :integration
    test "a profile at the limit is saved and compiled, and one over it is refused at save", %{
      actor: actor,
      agent_id: agent_id,
      gateway_id: gateway_id
    } do
      for _index <- 1..3, do: create_gateway_device(actor, gateway_id)

      profile = create_gateway_profile(gateway_id, actor, %{agent_ids: [agent_id]})
      assert {:ok, config} = SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
      assert length(config["targets"]) == 3
      refute_received {:target_limit_exceeded, _measurements, _metadata}

      create_gateway_device(actor, gateway_id)
      over = %{name: "Over #{gateway_id}", agent_ids: [agent_id]}

      assert {:error, error} =
               gateway_id |> gateway_profile_changeset(actor, over) |> Ash.create(actor: actor)

      message = Exception.message(error)
      assert message =~ ~s(SNMP profile "Over #{gateway_id}")
      assert message =~ "more than 3 targets for agent #{agent_id}"
      assert message =~ "counted 4"
      assert message =~ "Narrow the target query or split the profile across agents"

      # A disabled profile is not judged, so one over the limit can be parked.
      assert {:ok, _disabled} =
               gateway_id
               |> gateway_profile_changeset(actor, Map.put(over, :enabled, false))
               |> Ash.create(actor: actor)
    end

    @tag :integration
    test "a profile that grows past the limit compiles to no targets and other profiles still compile",
         %{actor: actor, agent_id: agent_id, gateway_id: gateway_id} do
      for _index <- 1..3, do: create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor, %{agent_ids: [agent_id]})

      other_gateway = "other-#{gateway_id}"
      for _index <- 1..2, do: create_gateway_device(actor, other_gateway)
      other = create_gateway_profile(other_gateway, actor, %{agent_ids: [agent_id]})

      create_gateway_device(actor, gateway_id)
      profile_id = profile.id

      assert {:ok, refused} = SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
      assert refused["targets"] == []
      assert refused["enabled"] == false
      assert refused["profile_id"] == profile_id

      assert_received {:target_limit_exceeded, %{count: 1, targets: 4, limit: 3},
                       %{profile_id: ^profile_id, agent_id: ^agent_id}}

      assert {:ok, other_config} = SNMPCompiler.compile_profile(other, actor, agent_id: agent_id)
      assert length(other_config["targets"]) == 2

      # Move the profile to an agent using the default limit.
      wide_agent = "wide-#{agent_id}"

      reassigned =
        profile
        |> Ash.Changeset.for_update(:update, %{agent_ids: [wide_agent]}, actor: actor)
        |> Ash.update!(actor: actor)

      assert {:ok, wide} = SNMPCompiler.compile_profile(reassigned, actor, agent_id: wide_agent)

      assert length(wide["targets"]) == 4
    end

    @tag :integration
    test "explicit targets count toward the limit only while they have a counter", %{
      actor: actor,
      agent_id: agent_id,
      gateway_id: gateway_id
    } do
      for _index <- 1..2, do: create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor, %{agent_ids: [agent_id]})

      [first, second] =
        for index <- 1..2 do
          host = ServiceRadar.TestSupport.unique_device_ip()
          name = "Explicit #{index} #{gateway_id}"
          explicit_target(profile, name, host, %{community: "public"}, actor)
        end

      compiled_ids = fn ->
        assert {:ok, %{"targets" => targets}} =
                 SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

        Enum.map(targets, & &1["id"])
      end

      save = fn ->
        profile |> Ash.Changeset.for_update(:update, %{retries: 2}) |> Ash.update(actor: actor)
      end

      assert compiled_ids.() == []
      assert_received {:target_limit_exceeded, %{targets: 4, limit: 3}, _metadata}
      assert {:error, _over_limit} = save.()

      for {disabled, polled} <- [{first, second}, {second, first}] do
        SNMPOIDConfig
        |> Ash.Query.filter(snmp_target_id == ^disabled.id)
        |> Ash.read!(actor: actor)
        |> Enum.each(&Ash.destroy!(&1, actor: actor))

        if !Enum.any?(Ash.load!(polled, :oid_configs, actor: actor).oid_configs),
          do: poll_uptime(polled, actor)

        ids = compiled_ids.()
        assert length(ids) == 3
        assert polled.id in ids
        refute disabled.id in ids
        assert {:ok, _saved} = save.()
        assert Ash.get!(SNMPTarget, disabled.id, actor: actor).name == disabled.name
      end

      refute_received {:target_limit_exceeded, _measurements, _metadata}
    end
  end

  describe "more than one definition of an OID" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      unique = System.unique_integer([:positive])
      handler = "snmp-ambiguous-oid-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :ambiguous_oid],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:ambiguous_oid, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, actor: SystemActor.system(:test), gateway_id: "gw-ambiguous-#{unique}"}
    end

    @tag :integration
    test "conflicting definitions refuse only the target or templates that hold them", %{
      actor: actor,
      gateway_id: gateway_id
    } do
      device = create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor)
      agent_id = "agent-#{gateway_id}"

      [same, tuned] =
        for {name, scale} <- [{"Same", 1.0}, {"Tuned", 8.0}] do
          host = ServiceRadar.TestSupport.unique_device_ip()
          own = %{community: "public"}
          target = explicit_target(profile, "#{name} #{gateway_id}", host, own, actor)

          SNMPOIDConfig
          |> Ash.Changeset.for_create(
            :create,
            %{
              snmp_target_id: target.id,
              oid: "1.3.6.1.2.1.1.3.0",
              name: "sysUpTime",
              scale: scale
            },
            actor: actor
          )
          |> Ash.create!(actor: actor)

          target
        end

      compile = fn profile ->
        assert {:ok, %{"targets" => targets}} =
                 SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

        Map.new(targets, &{&1["id"], Enum.map(&1["oids"], fn oid -> oid["oid"] end)})
      end

      targets = compile.(profile)
      assert Enum.sort(Map.keys(targets)) == Enum.sort([device.uid, same.id])
      assert targets[same.id] == [".1.3.6.1.2.1.1.3.0"]

      {profile_id, tuned_id} = {profile.id, tuned.id}

      assert_received {:ambiguous_oid, %{count: 1},
                       %{profile_id: ^profile_id, target_id: ^tuned_id, agent_id: ^agent_id}}

      refute_received {:ambiguous_oid, _measurements, _metadata}

      stored = Ash.load!(tuned, :oid_configs, actor: actor).oid_configs

      assert stored |> Enum.map(&{&1.oid, &1.scale}) |> Enum.sort() ==
               [{".1.3.6.1.2.1.1.3.0", 1.0}, {"1.3.6.1.2.1.1.3.0", 8.0}]

      with_template = fn scale ->
        template =
          SNMPOIDTemplate
          |> Ash.Changeset.for_create(:create, %{
            name: "Octets #{scale} #{gateway_id}",
            vendor: "custom",
            oids: [
              %{
                oid: "1.3.6.1.2.1.2.2.1.10.1",
                name: "ifInOctets",
                data_type: "counter",
                scale: scale,
                delta: true
              }
            ]
          })
          |> Ash.create!(actor: actor)

        profile
        |> Ash.Changeset.for_update(:update, %{
          oid_template_ids: profile.oid_template_ids ++ [template.id]
        })
        |> Ash.update!(actor: actor)
      end

      assert compile.(with_template.(1.0))[device.uid] == [".1.3.6.1.2.1.2.2.1.10.1"]
      assert Map.keys(compile.(with_template.(8.0))) == [same.id]
      assert_received {:ambiguous_oid, _, %{profile_id: ^profile_id, target_id: nil}}
    end

    @tag :integration
    test "an agent owning only targets that emit no OIDs reads no encrypted credentials", %{
      actor: actor,
      gateway_id: gateway_id
    } do
      profile = create_gateway_profile(gateway_id, actor)
      agent_id = "agent-#{gateway_id}"
      own = %{community: "target-secret"}

      tuned =
        explicit_target(
          profile,
          "Tuned #{gateway_id}",
          ServiceRadar.TestSupport.unique_device_ip(),
          own,
          actor
        )

      SNMPOIDConfig
      |> Ash.Changeset.for_create(
        :create,
        %{snmp_target_id: tuned.id, oid: "1.3.6.1.2.1.1.3.0", name: "sysUpTime", scale: 8.0},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      silent =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(
            %{
              snmp_profile_id: profile.id,
              name: "Silent #{gateway_id}",
              host: ServiceRadar.TestSupport.unique_device_ip(),
              port: 161,
              version: :v2c
            },
            own
          ),
          actor: actor
        )
        |> Ash.create!(actor: actor)

      compile = fn ->
        credential_byte_reads(fn ->
          SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
        end)
      end

      {reads, queries, result} = compile.()

      assert {:ok, %{"targets" => []}} = result
      assert queries > 0
      assert reads == []

      {profile_id, tuned_id} = {profile.id, tuned.id}

      assert_received {:ambiguous_oid, %{count: 1},
                       %{profile_id: ^profile_id, target_id: ^tuned_id, agent_id: ^agent_id}}

      poll_uptime(silent, actor)
      silent_id = silent.id

      {reads, _queries, result} = compile.()

      assert {:ok, %{"targets" => [%{"id" => ^silent_id, "community" => "target-secret"}]}} =
               result

      assert reads != []
    end

    @tag :integration
    test "a target's conflict is logged once, and again when it returns after its OIDs were removed",
         %{actor: actor, gateway_id: gateway_id} do
      profile = create_gateway_profile(gateway_id, actor)
      host = ServiceRadar.TestSupport.unique_device_ip()
      name = "Tuned #{gateway_id}"
      target = explicit_target(profile, name, host, %{community: "public"}, actor)

      add_conflict = fn ->
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{snmp_target_id: target.id, oid: "1.3.6.1.2.1.1.3.0", name: "sysUpTime", scale: 8.0},
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end

      logged? = fn ->
        log =
          capture_log(fn ->
            assert {:ok, _config} =
                     SNMPCompiler.compile_profile(profile, actor, agent_id: "agent-#{gateway_id}")
          end)

        log =~ name
      end

      add_conflict.()
      assert logged?.()
      refute logged?.()

      target
      |> Ash.load!(:oid_configs, actor: actor)
      |> Map.fetch!(:oid_configs)
      |> Enum.each(&Ash.destroy!(&1, actor: actor))

      refute logged?.()

      poll_uptime(target, actor)
      add_conflict.()
      assert logged?.()
    end
  end

  describe "a target query with no OID to poll" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      unique = System.unique_integer([:positive])
      handler = "snmp-missing-oids-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :profile_without_oids],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:profile_without_oids, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, actor: SystemActor.system(:test), gateway_id: "gw-no-oids-#{unique}"}
    end

    @tag :integration
    test "is reported on compile until a template names an OID", %{
      actor: actor,
      gateway_id: gateway_id
    } do
      create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor, %{oid_template_ids: []})
      profile_id = profile.id
      agent_id = "agent-#{gateway_id}"

      assert {:ok, %{"targets" => []}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert_received {:profile_without_oids, %{count: 1},
                       %{profile_id: ^profile_id, agent_id: ^agent_id}}

      {:ok, template} = create_read_failure_template("Polled #{gateway_id}", actor)

      profile =
        profile
        |> Ash.Changeset.for_update(:update, %{oid_template_ids: [template.id]})
        |> Ash.update!(actor: actor)

      assert {:ok, %{"targets" => [_target]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      refute_received {:profile_without_oids, _measurements, _metadata}
    end

    @tag :integration
    test "the default profile's built-in templates compile uptime and walked interface counters",
         %{actor: actor, gateway_id: gateway_id} do
      assert {:ok, _created} = BuiltinTemplates.seed(actor)
      create_gateway_device(actor, gateway_id)

      profile =
        create_gateway_profile(gateway_id, actor, %{
          oid_template_ids: BuiltinTemplates.default_profile_template_ids()
        })

      assert {:ok, %{"targets" => [target]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: "agent-#{gateway_id}")

      oids = Map.new(target["oids"], &{&1["name"], &1})

      assert %{"oid" => ".1.3.6.1.2.1.1.3.0"} = uptime = oids["sysUpTime"]
      refute Map.has_key?(uptime, "mode")

      assert %{"oid" => ".1.3.6.1.2.1.31.1.1.1.6", "mode" => "walk", "delta" => true} =
               oids["ifHCInOctets"]

      walked =
        ~w(ifHCOutOctets ifHCInUcastPkts ifHCOutUcastPkts ifInErrors ifOutErrors) ++
          ~w(ifInDiscards ifOutDiscards ifOperStatus)

      for name <- walked, do: assert(oids[name]["mode"] == "walk", "#{name} is not walked")

      refute_received {:profile_without_oids, _measurements, _metadata}
    end
  end

  # remove-snmp-unbound-host-rule-fallback: a credential rule reaches an explicit
  # target only through its target query, which selects devices; a host that
  # belongs to no device is selected by no rule, whatever the rule's scope or
  # priority.
  describe "explicit targets and SNMP credential rules" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      unique = System.unique_integer([:positive])
      handler = "snmp-target-without-credential-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :target_without_credential],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:target_without_credential, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      actor = SystemActor.system(:test)
      agent_id = "agent-explicit-#{unique}"

      # Two rules on one agent, each written for one device.
      for {name, priority} <- [{"host01", 10}, {"host02", 20}] do
        secret = create_snmp_secret("#{name} #{unique}", "#{name}-community", actor)

        NetworkCredentialRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "#{name} rule #{unique}",
            provider: "snmp",
            auth_method: :community,
            purpose: "snmp_monitoring",
            priority: priority,
            target_query: ~s(in:devices hostname:"#{name}-#{unique}.example.com"),
            scope_type: :agent,
            scope_value: agent_id,
            secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end

      profile = scope_profile(actor, "explicit-#{unique}", [agent_id], nil)

      {:ok, actor: actor, agent_id: agent_id, profile: profile, unique: unique}
    end

    @tag :integration
    test "a host no device holds gets neither rule, and is reported when it has no credential",
         %{actor: actor, agent_id: agent_id, profile: profile} do
      host = ServiceRadar.TestSupport.unique_device_ip()
      target = explicit_target(profile, "Unbound", host, %{}, actor)
      target_id = target.id

      assert {:ok, %{"targets" => []}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert_received {:target_without_credential, %{count: 1},
                       %{target_id: ^target_id, agent_id: ^agent_id}}
    end

    @tag :integration
    test "a host no device holds is polled with its own credential, not a rule's",
         %{actor: actor, agent_id: agent_id, profile: profile, unique: unique} do
      own = create_snmp_secret("Own #{unique}", "own-community", actor)
      host = ServiceRadar.TestSupport.unique_device_ip()
      explicit_target(profile, "OwnCredential", host, %{credential_secret_id: own.id}, actor)

      assert {:ok, %{"targets" => [%{"host" => ^host, "community" => "own-community"}]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      refute_received {:target_without_credential, _measurements, _metadata}
    end

    # explicit-snmp-target-credential-precedence: a rule whose target query
    # selects the device comes before the target's own credential.
    @tag :integration
    test "a host whose device a rule selects is polled with that rule's credential, not its own",
         %{actor: actor, agent_id: agent_id, profile: profile, unique: unique} do
      host = ServiceRadar.TestSupport.unique_device_ip()
      explicit_device(host, "host02-#{unique}.example.com", actor)
      own = create_snmp_secret("Own #{unique}", "own-community", actor)
      explicit_target(profile, "Bound", host, %{credential_secret_id: own.id}, actor)

      assert {:ok, %{"targets" => [%{"host" => ^host, "community" => "host02-community"}]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
    end

    # The device override comes before any rule and the target's own credential.
    @tag :integration
    test "a host whose device has an SNMP override is polled with the override",
         %{actor: actor, agent_id: agent_id, profile: profile, unique: unique} do
      host = ServiceRadar.TestSupport.unique_device_ip()
      device = explicit_device(host, "host02-#{unique}.example.com", actor)

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: device.uid, version: :v2c, community: "override-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      own = create_snmp_secret("Own #{unique}", "own-community", actor)
      explicit_target(profile, "Overridden", host, %{credential_secret_id: own.id}, actor)

      assert {:ok, %{"targets" => [%{"host" => ^host, "community" => "override-community"}]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
    end

    # With no override or rule, the target's own credential comes first and
    # its profile's after it, whether or not a device holds the host.
    @tag :integration
    test "a target no rule selects is polled with its own credential, else its profile's",
         %{actor: actor, agent_id: agent_id, unique: unique} do
      profile_secret = create_snmp_secret("Profile #{unique}", "profile-community", actor)

      profile =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Synthetic explicit with credential #{unique}",
            enabled: true,
            agent_ids: [agent_id],
            credential_secret_id: profile_secret.id
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      own = create_snmp_secret("Own #{unique}", "own-community", actor)

      [own_host, device_host, unbound_host] =
        for _ <- 1..3, do: ServiceRadar.TestSupport.unique_device_ip()

      explicit_device(own_host, "host03-#{unique}.example.com", actor)
      explicit_device(device_host, "host04-#{unique}.example.com", actor)
      explicit_target(profile, "Own", own_host, %{credential_secret_id: own.id}, actor)
      explicit_target(profile, "DeviceNoCredential", device_host, %{}, actor)
      explicit_target(profile, "UnboundNoCredential", unbound_host, %{}, actor)

      assert {:ok, %{"targets" => targets}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert Map.new(targets, &{&1["host"], &1["community"]}) == %{
               own_host => "own-community",
               device_host => "profile-community",
               unbound_host => "profile-community"
             }
    end

    @tag :integration
    test "interface selections change a target's OIDs and never its name or credential",
         %{actor: actor, agent_id: agent_id, unique: unique} do
      profile_secret = create_snmp_secret("Profile #{unique}", "profile-community", actor)

      own = create_snmp_secret("Own #{unique}", "own-community", actor)

      legacy = %{
        version: :v3,
        username: "synthetic-user",
        security_level: :auth_no_priv,
        auth_protocol: :sha256,
        auth_password: "synthetic-auth-password"
      }

      [legacy_host, reusable_host, new_host] =
        hosts = for _ <- 1..3, do: ServiceRadar.TestSupport.unique_device_ip()

      devices =
        for {host, index} <- Enum.with_index(hosts, 5) do
          errors = %{
            "name" => "ifInErrors",
            "oid" => ".1.3.6.1.2.1.2.2.1.14",
            "data_type" => "counter"
          }

          discovered_port(host, "host0#{index}-#{unique}.example.com", [errors], actor)
        end

      profile = interface_selection_profile(devices, agent_id, unique, actor)

      for device <- devices do
        assert {:ok, %{profile: %{id: id}}} =
                 CredentialResolver.describe_for_device(device.uid, actor)

        assert id == profile.id
      end

      before =
        for {host, attrs} <- [
              {legacy_host, legacy},
              {reusable_host, %{credential_secret_id: own.id}}
            ] do
          explicit_target(profile, "Core Router #{host}", host, attrs, actor)
        end

      select = fn metrics ->
        for device <- devices do
          attrs = %{metrics_enabled: metrics != [], metrics_selected: metrics}

          {:ok, _} =
            InterfaceSettings.upsert(device.uid, "ifindex:7", attrs,
              actor: actor,
              context: %{metric_source: :snmp}
            )
        end
      end

      stored = fn ->
        SNMPTarget
        |> Ash.Query.filter(snmp_profile_id == ^profile.id)
        |> Ash.read!(actor: actor)
        |> Map.new(&{&1.host, &1})
      end

      fields = [
        :id,
        :name,
        :version,
        :username,
        :security_level,
        :auth_protocol,
        :priv_protocol,
        :community_encrypted,
        :auth_password_encrypted,
        :priv_password_encrypted,
        :credential_secret_id
      ]

      kept? = fn ->
        targets = stored.()
        Enum.all?(before, &(Map.take(targets[&1.host], fields) == Map.take(&1, fields)))
      end

      select.(["ifInErrors"])
      assert kept?.()
      refute is_map_key(stored.(), new_host)

      profile =
        profile
        |> Ash.Changeset.for_update(
          :bind_reusable_credential,
          %{credential_secret_id: profile_secret.id},
          actor: actor
        )
        |> Ash.update!(actor: actor)

      select.(["ifInErrors"])
      assert kept?.()

      assert %SNMPTarget{} = created = stored.()[new_host]
      refute CredentialResolver.record_has_credential?(created)
      assert created.name == "snmp_" <> String.replace(new_host, ".", "_")

      assert {:ok, %{"targets" => targets}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      by_host = Map.new(targets, &{&1["host"], &1})
      assert by_host[legacy_host]["version"] == "v3"
      assert by_host[legacy_host]["v3_auth"]["username"] == "synthetic-user"
      assert by_host[legacy_host]["v3_auth"]["auth_password"] == "synthetic-auth-password"
      assert by_host[reusable_host]["community"] == "own-community"
      assert by_host[new_host]["community"] == "profile-community"

      for host <- hosts do
        assert Enum.any?(by_host[host]["oids"], &(&1["oid"] == ".1.3.6.1.2.1.2.2.1.14.7"))
      end

      for target <- before do
        SNMPOIDConfig
        |> Ash.Query.filter(snmp_target_id == ^target.id and name == "sysUpTime")
        |> Ash.read!(actor: actor)
        |> Enum.each(&Ash.destroy!(&1, actor: actor))
      end

      select.([])
      assert kept?.()
      assert stored.()[new_host].id == created.id

      assert {:ok, %{"enabled" => false, "targets" => []}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      select_one = %{metrics_enabled: true, metrics_selected: ["ifInErrors"]}

      {:ok, _} =
        InterfaceSettings.upsert(hd(devices).uid, "ifindex:7", select_one,
          actor: actor,
          context: %{metric_source: :snmp}
        )

      assert {:ok, %{"enabled" => true, "targets" => [%{"host" => ^legacy_host}]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
    end

    test "packet counters added for octets never repeat a configured name or OID",
         %{actor: actor, agent_id: agent_id, unique: unique} do
      secret = create_snmp_secret("Packets #{unique}", "packet-community", actor)
      low = ".1.3.6.1.2.1.2.2.1"
      high = ".1.3.6.1.2.1.31.1.1.1"

      catalog = fn wide ->
        for {name, low_column, high_column} <- [
              {"ifInOctets", 10, 6},
              {"ifInUcastPkts", 11, 7},
              {"ifOutOctets", 16, 10},
              {"ifOutUcastPkts", 17, 11}
            ] do
          %{
            "name" => name,
            "oid" => "#{low}.#{low_column}",
            "data_type" => "counter",
            "supports_64bit" => name in wide,
            "oid_64bit" => if(name in wide, do: "#{high}.#{high_column}", else: "")
          }
        end
      end

      discovered = [
        {catalog.(["ifInOctets", "ifOutUcastPkts"]),
         %{
           "ifInOctets::ifindex:7" => "#{high}.6.7",
           "ifInUcastPkts::ifindex:7" => "#{low}.11.7",
           "ifOutOctets::ifindex:7" => "#{low}.16.7",
           "ifOutUcastPkts::ifindex:7" => "#{high}.11.7"
         }},
        {catalog.(["ifInUcastPkts", "ifOutOctets"]),
         %{
           "ifInOctets::ifindex:7" => "#{low}.10.7",
           "ifInUcastPkts::ifindex:7" => "#{high}.7.7",
           "ifOutOctets::ifindex:7" => "#{high}.10.7",
           "ifOutUcastPkts::ifindex:7" => "#{low}.17.7"
         }}
      ]

      bare = &String.trim_leading(&1, ".")
      [{dotted_catalog, dotted_oids} | _] = discovered

      bare_catalog =
        Enum.map(
          dotted_catalog,
          &%{&1 | "oid" => bare.(&1["oid"]), "oid_64bit" => bare.(&1["oid_64bit"])}
        )

      discovered = [{bare_catalog, dotted_oids} | discovered]

      configured = [
        {%{
           "ifInOctets::ifindex:7" => bare.("#{low}.10.7"),
           "ifOutOctets::ifindex:7" => bare.("#{high}.10.7"),
           "Uplink packets" => bare.("#{low}.11.7")
         },
         %{
           "ifInOctets::ifindex:7" => "#{low}.10.7",
           "ifOutOctets::ifindex:7" => "#{high}.10.7",
           "Uplink packets" => "#{low}.11.7",
           "ifOutUcastPkts::ifindex:7" => "#{high}.11.7"
         }},
        {%{"ifInOctets::ifindex:7" => "#{low}.10.7", "ifOutOctets::ifindex:7" => "#{high}.10.7"},
         %{
           "ifInUcastPkts::ifindex:7" => "#{low}.11.7",
           "ifOutUcastPkts::ifindex:7" => "#{high}.11.7"
         }},
        {%{"ifInOctets::ifindex:7" => "#{high}.6.7", "Uplink packets" => "#{high}.7.7"}, %{}},
        {%{"ifOutOctets" => "#{low}.16.7", "ifOutUcastPkts" => "#{high}.11.9"}, %{}},
        {%{
           "ifInOctets::ifindex:7" => "#{low}.10.7",
           "ifHCInOctets::ifindex:7" => "#{high}.6.7"
         },
         %{
           "ifInUcastPkts::ifindex:7" => "#{low}.11.7",
           "ifHCInUcastPkts::ifindex:7" => "#{high}.7.7"
         }}
      ]

      ports =
        for {{metrics, expected}, index} <- Enum.with_index(discovered, 5) do
          host = ServiceRadar.TestSupport.unique_device_ip()
          hostname = "host0#{index}-#{unique}.example.com"
          {host, discovered_port(host, hostname, metrics, actor), expected}
        end

      devices = for {_host, device, _expected} <- ports, do: device
      profile = interface_selection_profile(devices, agent_id, unique, actor)
      own = %{credential_secret_id: secret.id}

      selected =
        for {host, device, expected} <- ports do
          explicit_target(profile, "Discovered #{host}", host, own, actor)

          {:ok, _} =
            InterfaceSettings.upsert(
              device.uid,
              "ifindex:7",
              %{metrics_enabled: true, metrics_selected: ["ifInOctets", "ifOutOctets"]},
              actor: actor,
              context: %{metric_source: :snmp}
            )

          {host, expected}
        end

      stored =
        for {rows, added} <- configured do
          host = ServiceRadar.TestSupport.unique_device_ip()
          target = explicit_target(profile, "Configured #{host}", host, own, actor)

          for {name, oid} <- rows do
            SNMPOIDConfig
            |> Ash.Changeset.for_create(
              :create,
              %{snmp_target_id: target.id, oid: oid, name: name, data_type: :counter, scale: 8.0},
              actor: actor
            )
            |> Ash.create!(actor: actor)
          end

          {host, Map.merge(rows, added)}
        end

      assert {:ok, %{"targets" => targets}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      by_host = Map.new(targets, &{&1["host"], &1["oids"]})

      for {host, expected} <- selected ++ stored do
        expected = Map.put(expected, "sysUpTime", ".1.3.6.1.2.1.1.3.0")
        compiled = Enum.map(by_host[host], &{&1["name"], &1["oid"]})
        assert Enum.sort(compiled) == Enum.sort(expected)
      end

      for {{rows, _added}, {host, _expected}} <- Enum.zip(configured, stored),
          oid <- by_host[host],
          is_map_key(rows, oid["name"]) do
        assert oid["scale"] == 8.0
      end
    end
  end

  defp discovered_port(host, hostname, metrics, actor) do
    device = explicit_device(host, hostname, actor)

    Interface
    |> Ash.Changeset.for_create(:create, %{
      timestamp: DateTime.truncate(DateTime.utc_now(), :second),
      device_id: device.uid,
      interface_uid: "ifindex:7",
      if_index: 7,
      device_ip: host,
      available_metrics: metrics
    })
    |> Ash.create!(actor: actor)

    device
  end

  # Targeted above every other profile, so which one is the default does not matter.
  defp interface_selection_profile(devices, agent_id, unique, actor) do
    uids = Enum.map_join(devices, ",", &inspect(&1.uid))

    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Synthetic interface selections #{unique}",
        agent_ids: [agent_id],
        priority: 1_000_000,
        target_query: "in:devices uid:(#{uids})"
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp explicit_device(host, hostname, actor) do
    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: "sr:" <> Ecto.UUID.generate(),
      hostname: hostname,
      ip: host
    })
    |> Ash.create!(actor: actor)
  end

  defp explicit_target(profile, name, host, attrs, actor) do
    target =
      SNMPTarget
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{snmp_profile_id: profile.id, name: name, host: host, port: 161, version: :v2c},
          attrs
        ),
        actor: actor
      )
      |> Ash.create!(actor: actor)

    poll_uptime(target, actor)
    target
  end

  defp poll_uptime(target, actor) do
    SNMPOIDConfig
    |> Ash.Changeset.for_create(
      :create,
      %{snmp_target_id: target.id, oid: ".1.3.6.1.2.1.1.3.0", name: "sysUpTime"},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp create_gateway_profile(gateway_id, actor, attrs \\ %{}) do
    gateway_id |> gateway_profile_changeset(actor, attrs) |> Ash.create!(actor: actor)
  end

  defp gateway_profile_changeset(gateway_id, actor, attrs) do
    unique = System.unique_integer([:positive])
    {:ok, template} = create_read_failure_template("Template #{gateway_id} #{unique}", actor)

    Ash.Changeset.for_create(
      SNMPProfile,
      :create,
      Map.merge(
        %{
          name: "Profile #{gateway_id}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices gateway_id:"#{gateway_id}"),
          oid_template_ids: [template.id],
          version: :v2c,
          community: "public"
        },
        attrs
      )
    )
  end

  defp create_snmp_secret(name, payload, actor) do
    NetworkCredentialSecret
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, provider: "snmp", credential_kind: :opaque, secret_payload: payload},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp resolution_audits(secret, actor) do
    {:ok, audits} = CredentialSecretResolutionAudit.list_for_secret(secret.id, actor: actor)
    audits
  end

  defp create_gateway_device(actor, gateway_id, attrs \\ %{}) do
    Device
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "host-#{System.unique_integer([:positive])}.example.com",
          ip: ServiceRadar.TestSupport.unique_device_ip(),
          gateway_id: gateway_id,
          partition: "default"
        },
        attrs
      )
    )
    |> Ash.create!(actor: actor)
  end

  defp create_interface(actor, device, interface_uid, if_name) do
    Interface
    |> Ash.Changeset.for_create(:create, %{
      timestamp: DateTime.truncate(DateTime.utc_now(), :second),
      device_id: device.uid,
      interface_uid: interface_uid,
      if_name: if_name
    })
    |> Ash.create!(actor: actor)
  end

  defp target_ids(config), do: MapSet.new(config["targets"], & &1["id"])

  # Counts the queries the calling process issues while `fun` runs.
  defp counting_queries(fun) do
    handler = "snmp-compiler-queries-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test_pid, do: send(test_pid, :repo_query)
        end,
        nil
      )

    try do
      result = fun.()
      {drain_queries(0), result}
    after
      :telemetry.detach(handler)
    end
  end

  defp credential_byte_reads(fun) do
    handler = "snmp-compiler-byte-reads-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {:repo_sql, metadata[:query]})
        end,
        nil
      )

    try do
      result = fun.()
      {reads, queries} = drain_byte_reads([], 0)
      {reads, queries, result}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain_byte_reads(reads, queries) do
    receive do
      {:repo_sql, sql} ->
        if returns_encrypted_column?(sql),
          do: drain_byte_reads([sql | reads], queries + 1),
          else: drain_byte_reads(reads, queries + 1)
    after
      0 -> {Enum.reverse(reads), queries}
    end
  end

  defp returns_encrypted_column?("SELECT " <> rest) do
    rest
    |> select_list()
    |> Enum.any?(&Regex.match?(~r/^\w+\."\w+_encrypted"$/, String.trim(&1)))
  end

  defp returns_encrypted_column?(_sql), do: false

  defp select_list(sql), do: select_list(sql, 0, "", [])

  defp select_list("", _depth, current, items), do: [current | items]
  defp select_list(" FROM " <> _rest, 0, current, items), do: [current | items]

  defp select_list("," <> rest, 0, current, items),
    do: select_list(rest, 0, "", [current | items])

  defp select_list("(" <> rest, depth, current, items),
    do: select_list(rest, depth + 1, current <> "(", items)

  defp select_list(")" <> rest, depth, current, items),
    do: select_list(rest, depth - 1, current <> ")", items)

  defp select_list(<<char::utf8, rest::binary>>, depth, current, items),
    do: select_list(rest, depth, <<current::binary, char::utf8>>, items)

  defp drain_queries(count) do
    receive do
      :repo_query -> drain_queries(count + 1)
    after
      0 -> count
    end
  end

  defp collect_page(page, devices), do: {:cont, devices ++ page}

  defp unique_test_ip(a, b, value) do
    third = rem(value, 250) + 1
    fourth = rem(div(value, 250), 250) + 1
    "#{a}.#{b}.#{third}.#{fourth}"
  end
end
