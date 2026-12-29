defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerCredentialOwnershipTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerDedupFixtures
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Credentials.CredentialSecretProvider
  alias ServiceRadar.Credentials.NetworkCredentialSecret

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      setup_dedup()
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
  end
end
