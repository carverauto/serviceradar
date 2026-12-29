defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerTargetsTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  describe "compile/3" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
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
  end
end
