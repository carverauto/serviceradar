defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerSharedEndpointsTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerDedupFixtures
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.DeviceSNMPCredential

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      setup_dedup()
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
  end
end
