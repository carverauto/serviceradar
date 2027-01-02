defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerOIDConflictsTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  describe "more than one definition of an OID" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      unique = System.unique_integer([:positive])
      handler = "snmp-ambiguous-oid-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :ambiguous_oid],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:ambiguous_oid, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, actor: SystemActor.system(:test), gateway_id: "gw-ambiguous-#{unique}"}
    end

    @tag :integration
    test "conflicting definitions refuse only the target or templates that hold them", %{
      actor: actor,
      gateway_id: gateway_id
    } do
      device = create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor)
      agent_id = "agent-#{gateway_id}"

      [same, tuned] =
        for {name, scale} <- [{"Same", 1.0}, {"Tuned", 8.0}] do
          host = ServiceRadar.TestSupport.unique_device_ip()
          own = %{community: "public"}
          target = explicit_target(profile, "#{name} #{gateway_id}", host, own, actor)

          SNMPOIDConfig
          |> Ash.Changeset.for_create(
            :create,
            %{
              snmp_target_id: target.id,
              oid: "1.3.6.1.2.1.1.3.0",
              name: "sysUpTime",
              scale: scale
            },
            actor: actor
          )
          |> Ash.create!(actor: actor)

          target
        end

      compile = fn profile ->
        assert {:ok, %{"targets" => targets}} =
                 SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

        Map.new(targets, &{&1["id"], Enum.map(&1["oids"], fn oid -> oid["oid"] end)})
      end

      targets = compile.(profile)
      assert Enum.sort(Map.keys(targets)) == Enum.sort([device.uid, same.id])
      assert targets[same.id] == [".1.3.6.1.2.1.2.2.1.10.1", ".1.3.6.1.2.1.1.3.0"]

      {profile_id, tuned_id} = {profile.id, tuned.id}

      assert_received {:ambiguous_oid, %{count: 1},
                       %{profile_id: ^profile_id, target_id: ^tuned_id, agent_id: ^agent_id}}

      refute_received {:ambiguous_oid, _measurements, _metadata}

      stored = Ash.load!(tuned, :oid_configs, actor: actor).oid_configs

      assert stored |> Enum.map(&{&1.oid, &1.scale}) |> Enum.sort() ==
               [{".1.3.6.1.2.1.1.3.0", 1.0}, {"1.3.6.1.2.1.1.3.0", 8.0}]

      with_template = fn scale ->
        template =
          SNMPOIDTemplate
          |> Ash.Changeset.for_create(:create, %{
            name: "Octets #{scale} #{gateway_id}",
            vendor: "custom",
            oids: [
              %{
                oid: "1.3.6.1.2.1.2.2.1.10.1",
                name: "ifInOctets",
                data_type: "counter",
                scale: scale,
                delta: true
              }
            ]
          })
          |> Ash.create!(actor: actor)

        profile
        |> Ash.Changeset.for_update(:update, %{
          oid_template_ids: profile.oid_template_ids ++ [template.id]
        })
        |> Ash.update!(actor: actor)
      end

      assert compile.(with_template.(1.0))[device.uid] == [".1.3.6.1.2.1.2.2.1.10.1"]
      assert Map.keys(compile.(with_template.(8.0))) == [same.id]
      assert_received {:ambiguous_oid, _, %{profile_id: ^profile_id, target_id: nil}}
    end

    @tag :integration
    test "an agent owning only targets that emit no OIDs reads no encrypted credentials", %{
      actor: actor,
      gateway_id: gateway_id
    } do
      profile = create_gateway_profile(gateway_id, actor)
      agent_id = "agent-#{gateway_id}"
      own = %{community: "target-secret"}

      tuned =
        explicit_target(
          profile,
          "Tuned #{gateway_id}",
          ServiceRadar.TestSupport.unique_device_ip(),
          own,
          actor
        )

      SNMPOIDConfig
      |> Ash.Changeset.for_create(
        :create,
        %{snmp_target_id: tuned.id, oid: "1.3.6.1.2.1.1.3.0", name: "sysUpTime", scale: 8.0},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      silent =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(
            %{
              snmp_profile_id: profile.id,
              name: "Silent #{gateway_id}",
              host: ServiceRadar.TestSupport.unique_device_ip(),
              port: 161,
              version: :v2c
            },
            own
          ),
          actor: actor
        )
        |> Ash.create!(actor: actor)

      compile = fn ->
        credential_byte_reads(fn ->
          SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
        end)
      end

      {reads, queries, result} = compile.()

      assert {:ok, %{"targets" => []}} = result
      assert queries > 0
      assert reads == []

      {profile_id, tuned_id} = {profile.id, tuned.id}

      assert_received {:ambiguous_oid, %{count: 1},
                       %{profile_id: ^profile_id, target_id: ^tuned_id, agent_id: ^agent_id}}

      poll_uptime(silent, actor)
      silent_id = silent.id

      {reads, _queries, result} = compile.()

      assert {:ok, %{"targets" => [%{"id" => ^silent_id, "community" => "target-secret"}]}} =
               result

      assert reads != []
    end

    @tag :integration
    test "a target's conflict is logged once, and again when it returns after its OIDs were removed",
         %{actor: actor, gateway_id: gateway_id} do
      profile = create_gateway_profile(gateway_id, actor)
      host = ServiceRadar.TestSupport.unique_device_ip()
      name = "Tuned #{gateway_id}"
      target = explicit_target(profile, name, host, %{community: "public"}, actor)

      add_conflict = fn ->
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{snmp_target_id: target.id, oid: "1.3.6.1.2.1.1.3.0", name: "sysUpTime", scale: 8.0},
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end

      logged? = fn ->
        log =
          capture_log(fn ->
            assert {:ok, _config} =
                     SNMPCompiler.compile_profile(profile, actor, agent_id: "agent-#{gateway_id}")
          end)

        log =~ name
      end

      add_conflict.()
      assert logged?.()
      refute logged?.()

      target
      |> Ash.load!(:oid_configs, actor: actor)
      |> Map.fetch!(:oid_configs)
      |> Enum.each(&Ash.destroy!(&1, actor: actor))

      refute logged?.()

      poll_uptime(target, actor)
      add_conflict.()
      assert logged?.()
    end
  end

  describe "a target query with no OID to poll" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      unique = System.unique_integer([:positive])
      handler = "snmp-missing-oids-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :profile_without_oids],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:profile_without_oids, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, actor: SystemActor.system(:test), gateway_id: "gw-no-oids-#{unique}"}
    end

    @tag :integration
    test "is reported on compile until a template names an OID", %{
      actor: actor,
      gateway_id: gateway_id
    } do
      create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor, %{oid_template_ids: []})
      profile_id = profile.id
      agent_id = "agent-#{gateway_id}"

      assert {:ok, %{"targets" => []}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      assert_received {:profile_without_oids, %{count: 1},
                       %{profile_id: ^profile_id, agent_id: ^agent_id}}

      {:ok, template} = create_read_failure_template("Polled #{gateway_id}", actor)

      profile =
        profile
        |> Ash.Changeset.for_update(:update, %{oid_template_ids: [template.id]})
        |> Ash.update!(actor: actor)

      assert {:ok, %{"targets" => [_target]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

      refute_received {:profile_without_oids, _measurements, _metadata}
    end

    @tag :integration
    test "the default profile's built-in templates compile uptime and walked interface counters",
         %{actor: actor, gateway_id: gateway_id} do
      assert {:ok, _created} = BuiltinTemplates.seed(actor)
      create_gateway_device(actor, gateway_id)

      profile =
        create_gateway_profile(gateway_id, actor, %{
          oid_template_ids: BuiltinTemplates.default_profile_template_ids()
        })

      assert {:ok, %{"targets" => [target]}} =
               SNMPCompiler.compile_profile(profile, actor, agent_id: "agent-#{gateway_id}")

      oids = Map.new(target["oids"], &{&1["name"], &1})

      assert %{"oid" => ".1.3.6.1.2.1.1.3.0"} = uptime = oids["sysUpTime"]
      refute Map.has_key?(uptime, "mode")

      assert %{"oid" => ".1.3.6.1.2.1.31.1.1.1.6", "mode" => "walk", "delta" => true} =
               oids["ifHCInOctets"]

      walked =
        ~w(ifHCOutOctets ifHCInUcastPkts ifHCOutUcastPkts ifInErrors ifOutErrors) ++
          ~w(ifInDiscards ifOutDiscards ifOperStatus)

      for name <- walked, do: assert(oids[name]["mode"] == "walk", "#{name} is not walked")

      refute_received {:profile_without_oids, _measurements, _metadata}
    end
  end

  defp credential_byte_reads(fun) do
    handler = "snmp-compiler-byte-reads-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {:repo_sql, metadata[:query]})
        end,
        nil
      )

    try do
      result = fun.()
      {reads, queries} = drain_byte_reads([], 0)
      {reads, queries, result}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain_byte_reads(reads, queries) do
    receive do
      {:repo_sql, sql} ->
        if returns_encrypted_column?(sql),
          do: drain_byte_reads([sql | reads], queries + 1),
          else: drain_byte_reads(reads, queries + 1)
    after
      0 -> {Enum.reverse(reads), queries}
    end
  end

  defp returns_encrypted_column?("SELECT " <> rest) do
    rest
    |> select_list()
    |> Enum.any?(&Regex.match?(~r/^\w+\."\w+_encrypted"$/, String.trim(&1)))
  end

  defp returns_encrypted_column?(_sql), do: false

  defp select_list(sql), do: select_list(sql, 0, "", [])

  defp select_list("", _depth, current, items), do: [current | items]
  defp select_list(" FROM " <> _rest, 0, current, items), do: [current | items]

  defp select_list("," <> rest, 0, current, items),
    do: select_list(rest, 0, "", [current | items])

  defp select_list("(" <> rest, depth, current, items),
    do: select_list(rest, depth + 1, current <> "(", items)

  defp select_list(")" <> rest, depth, current, items),
    do: select_list(rest, depth - 1, current <> ")", items)

  defp select_list(<<char::utf8, rest::binary>>, depth, current, items),
    do: select_list(rest, depth, <<current::binary, char::utf8>>, items)
end
