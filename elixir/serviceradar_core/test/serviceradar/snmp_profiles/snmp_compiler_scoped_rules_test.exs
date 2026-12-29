defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerScopedRulesTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerDedupFixtures
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.DeviceSNMPCredential

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      setup_dedup()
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
  end
end
