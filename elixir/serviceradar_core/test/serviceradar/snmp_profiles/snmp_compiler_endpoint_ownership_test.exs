defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerEndpointOwnershipTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerDedupFixtures
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Inventory.DeviceSNMPCredential

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      setup_dedup()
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
  end
end
