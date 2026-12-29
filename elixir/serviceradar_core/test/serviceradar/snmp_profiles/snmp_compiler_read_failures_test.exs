defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerReadFailuresTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile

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

  defp collect_page(page, devices), do: {:cont, devices ++ page}
end
