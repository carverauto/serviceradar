defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerExplicitTargetsTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  require Ash.Query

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

  describe "explicit targets on profiles with OID templates" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      actor = SystemActor.system(:test)
      assert {:ok, _created} = BuiltinTemplates.seed(actor)

      unique = System.unique_integer([:positive])
      gateway_id = "gw-merge-oids-#{unique}"
      agent_id = "agent-merge-oids-#{unique}"

      profile =
        create_gateway_profile(gateway_id, actor, %{
          agent_ids: [agent_id],
          oid_template_ids: BuiltinTemplates.default_profile_template_ids(),
          community: "profile-community"
        })

      {:ok, actor: actor, agent_id: agent_id, gateway_id: gateway_id, profile: profile}
    end

    @tag :integration
    test "merges sysUpTime and uncovered walks without re-adding walks for explicitly scoped OIDs",
         %{actor: actor, agent_id: agent_id, gateway_id: gateway_id, profile: profile} do
      device = create_gateway_device(actor, gateway_id)

      target =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "ScopedSwitch #{gateway_id}",
            host: device.ip,
            port: 161,
            version: :v2c,
            community: "explicit-community"
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      SNMPOIDConfig
      |> Ash.Changeset.for_create(
        :create,
        %{
          snmp_target_id: target.id,
          oid: ".1.3.6.1.2.1.31.1.1.1.6.29",
          name: "ifHCInOctets::ifindex:29",
          data_type: :counter,
          scale: 1.0,
          delta: true
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      assert {:ok, %{"targets" => [compiled]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert compiled["id"] == target.id
      assert compiled["community"] == "explicit-community"

      oids = Enum.map(compiled["oids"], & &1["oid"])
      assert oids == Enum.uniq(oids)

      assert ".1.3.6.1.2.1.31.1.1.1.6.29" in oids
      assert ".1.3.6.1.2.1.31.1.1.1.7.29" in oids
      assert ".1.3.6.1.2.1.1.3.0" in oids

      refute ".1.3.6.1.2.1.31.1.1.1.6" in oids
      refute ".1.3.6.1.2.1.31.1.1.1.7" in oids

      assert ".1.3.6.1.2.1.31.1.1.1.10" in oids
      assert ".1.3.6.1.2.1.2.2.1.8" in oids
    end

    @tag :integration
    test "does not duplicate an OID already configured on the explicit target",
         %{actor: actor, agent_id: agent_id, gateway_id: gateway_id, profile: profile} do
      device = create_gateway_device(actor, gateway_id)

      target =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "UptimeOverride #{gateway_id}",
            host: device.ip,
            port: 161,
            version: :v2c,
            community: "explicit-community"
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      SNMPOIDConfig
      |> Ash.Changeset.for_create(
        :create,
        %{
          snmp_target_id: target.id,
          oid: "1.3.6.1.2.1.1.3.0",
          name: "sysUpTime",
          data_type: :gauge,
          scale: 2.0,
          delta: false
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      assert {:ok, %{"targets" => [compiled]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert compiled["id"] == target.id

      uptime_entries = Enum.filter(compiled["oids"], &(&1["oid"] == ".1.3.6.1.2.1.1.3.0"))
      assert [%{"scale" => 2.0}] = uptime_entries
    end

    @tag :integration
    test "merges template OIDs into explicit targets when target_query returns no matching host",
         %{actor: actor, agent_id: agent_id, gateway_id: gateway_id} do
      profile =
        create_gateway_profile(gateway_id, actor, %{
          name: "Explicit No Query Match #{gateway_id}",
          agent_ids: [agent_id],
          target_query: nil,
          oid_template_ids: BuiltinTemplates.default_profile_template_ids(),
          community: "profile-community"
        })

      host = ServiceRadar.TestSupport.unique_device_ip()

      target =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "UnmatchedHost #{gateway_id}",
            host: host,
            port: 161,
            version: :v2c,
            community: "explicit-community"
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      SNMPOIDConfig
      |> Ash.Changeset.for_create(
        :create,
        %{
          snmp_target_id: target.id,
          oid: ".1.3.6.1.2.1.31.1.1.1.6.29",
          name: "ifHCInOctets::ifindex:29",
          data_type: :counter,
          scale: 1.0,
          delta: true
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

      assert {:ok, %{"targets" => [compiled]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert compiled["id"] == target.id
      assert compiled["host"] == host
      assert compiled["community"] == "explicit-community"

      oids = Enum.map(compiled["oids"], & &1["oid"])
      assert oids == Enum.uniq(oids)

      assert ".1.3.6.1.2.1.31.1.1.1.6.29" in oids
      assert ".1.3.6.1.2.1.31.1.1.1.7.29" in oids
      assert ".1.3.6.1.2.1.1.3.0" in oids

      refute ".1.3.6.1.2.1.31.1.1.1.6" in oids
      refute ".1.3.6.1.2.1.31.1.1.1.7" in oids

      assert ".1.3.6.1.2.1.31.1.1.1.10" in oids
      assert ".1.3.6.1.2.1.2.2.1.8" in oids
    end
  end
end
