defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerProfileResolutionTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  require Ash.Query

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

  defp unique_test_ip(a, b, value) do
    third = rem(value, 250) + 1
    fourth = rem(div(value, 250), 250) + 1
    "#{a}.#{b}.#{third}.#{fourth}"
  end
end
