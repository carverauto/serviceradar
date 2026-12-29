defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerAffinityTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerDedupFixtures
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      setup_dedup()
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
end
