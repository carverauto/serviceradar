defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerInvalidationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.DependencyDispatcher
  alias ServiceRadar.AgentConfig.DependencyResolvers
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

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
end
