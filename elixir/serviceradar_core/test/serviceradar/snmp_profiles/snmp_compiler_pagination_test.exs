defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerPaginationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.ConfigInvalidator
  alias ServiceRadar.Credentials.CredentialSecretResolutionAudit
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.SNMPProfiles.CredentialResolver
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  describe "a target query matching more devices than one page" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      {:ok, actor: SystemActor.system(:test)}
    end

    # Each fixture device carries a metadata map far larger than the columns a
    # target needs. Holding every matched device as a whole record needs several
    # times this cap; reading a page of target columns at a time does not grow
    # with the device count or with what else the records carry.
    @tag :integration
    @tag timeout: 300_000
    test "compiles inside the invalidation worker's heap cap", %{actor: actor} do
      parent = self()
      device_count = 520
      gateway_id = "gw-heap-#{System.unique_integer([:positive])}"
      metadata = Map.new(1..2_500, &{"attr_#{&1}", &1})

      for index <- 1..device_count do
        Device
        |> Ash.Changeset.for_create(:create, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "heap-#{index}.example.com",
          ip: ServiceRadar.TestSupport.unique_device_ip(),
          gateway_id: gateway_id,
          partition: "default",
          metadata: metadata
        })
        |> Ash.create!(actor: actor)
      end

      {:ok, template} = create_read_failure_template("Heap Cap #{gateway_id}", actor)

      profile =
        SNMPProfile
        |> Ash.Changeset.for_create(:create, %{
          name: "Heap Cap #{gateway_id}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices gateway_id:"#{gateway_id}"),
          oid_template_ids: [template.id],
          version: :v2c,
          community: "public"
        })
        |> Ash.create!(actor: actor)

      handler = "snmp-heap-cap-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        ConfigInvalidator.telemetry_event(),
        fn _event, _measurements, metadata, pid -> send(pid, {:invalidation, metadata}) end,
        parent
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      task_supervisor = Module.concat(__MODULE__, "HeapCapTasks")
      server = Module.concat(__MODULE__, "HeapCapInvalidator")
      start_supervised!({Task.Supervisor, name: task_supervisor})

      start_supervised!(
        {ConfigInvalidator,
         name: server,
         task_supervisor: task_supervisor,
         max_heap_words: 2_000_000,
         cache: fn _type -> :ok end,
         schedule: fn message, _delay -> send(parent, {:timer, message}) end,
         push: fn _type, _scope ->
           {:ok, config} = SNMPCompiler.compile_profile(profile, actor)
           send(parent, {:compiled_targets, length(config["targets"])})
         end}
      )

      assert ConfigInvalidator.request(server, :snmp) == :ok
      assert_receive {:timer, fire}
      send(server, fire)

      assert_receive {:invalidation, %{config_type: :snmp, status: status}}, 240_000
      assert status == :ok
      assert_received {:compiled_targets, ^device_count}
    end
  end

  describe "per-page lookups" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      {:ok, actor: SystemActor.system(:test)}
    end

    # Polling hosts and credentials are read for a whole page, so compiling 200
    # devices issues exactly the queries compiling 10 does. Resolving them one
    # device at a time costs several queries more for every device added.
    @tag :integration
    @tag timeout: 300_000
    test "a page costs the same queries whatever number of devices it holds", %{actor: actor} do
      gateway_id = "gw-batch-#{System.unique_integer([:positive])}"
      profile = create_gateway_profile(gateway_id, actor)

      parent = create_gateway_device(actor, "gw-other-#{gateway_id}")
      managed = create_gateway_device(actor, gateway_id, %{management_device_id: parent.uid})
      overridden = create_gateway_device(actor, gateway_id)

      # An alias is only preferred over a public canonical address.
      public_ip = "198.51.100.#{rem(System.unique_integer([:positive]), 200) + 1}"
      aliased = create_gateway_device(actor, gateway_id, %{ip: public_ip})
      plain = for _index <- 4..10, do: create_gateway_device(actor, gateway_id)

      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: overridden.uid, version: :v2c, community: "override-community"},
        actor: actor
      )
      |> Ash.create!(actor: actor)

      {:ok, alias_state} =
        DeviceAliasState.create_detected(
          %{
            device_id: aliased.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: "10.20.30.40",
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _confirmed} =
        DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)

      {small_queries, {:ok, small}} =
        counting_queries(fn -> SNMPCompiler.compile_profile(profile, actor) end)

      first_ten = [managed, overridden, aliased | plain]
      assert target_ids(small) == MapSet.new(first_ten, & &1.uid)

      by_id = Map.new(small["targets"], &{&1["id"], &1})
      assert by_id[managed.uid]["host"] == parent.ip
      assert by_id[overridden.uid]["community"] == "override-community"
      assert by_id[aliased.uid]["host"] == "10.20.30.40"
      assert by_id[hd(plain).uid]["host"] == hd(plain).ip
      assert by_id[hd(plain).uid]["community"] == "public"

      more =
        for _index <- 11..200, do: create_gateway_device(actor, gateway_id)

      {large_queries, {:ok, large}} =
        counting_queries(fn -> SNMPCompiler.compile_profile(profile, actor) end)

      assert target_ids(large) == MapSet.new(first_ten ++ more, & &1.uid)

      assert large_queries == small_queries,
             "compiling 200 devices took #{large_queries} queries, compiling 10 took #{small_queries}"
    end

    # One compile is one resolution pass. Each brokered secret it resolves is
    # audited once for the pass, with the number of devices it was resolved for;
    # a resolution made on its own still writes its own row.
    @tag :integration
    @tag timeout: 300_000
    test "a compile audits each brokered secret once, with its device count", %{actor: actor} do
      unique = System.unique_integer([:positive])
      gateway_id = "gw-broker-#{unique}"
      agent_id = "agent-broker-#{unique}"
      vendor = "Example Rule Vendor #{unique}"

      rule_secret = create_snmp_secret("Rule #{unique}", "rule-community", actor)
      profile_secret = create_snmp_secret("Profile #{unique}", "profile-community", actor)

      {:ok, template} = create_read_failure_template("Template #{gateway_id}", actor)

      profile =
        SNMPProfile
        |> Ash.Changeset.for_create(:create, %{
          name: "Profile #{gateway_id}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices gateway_id:"#{gateway_id}"),
          oid_template_ids: [template.id],
          version: :v2c,
          credential_secret_id: profile_secret.id
        })
        |> Ash.create!(actor: actor)

      rule =
        NetworkCredentialRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Batch rule #{unique}",
            provider: "snmp",
            auth_method: :community,
            purpose: "snmp_monitoring",
            target_query: ~s(in:devices vendor_name:"#{vendor}"),
            scope_type: :agent,
            scope_value: agent_id,
            secret_id: rule_secret.id
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

      ruled =
        for _index <- 1..120 do
          create_gateway_device(actor, gateway_id, %{vendor_name: vendor})
        end

      unruled = for _index <- 121..200, do: create_gateway_device(actor, gateway_id)

      {queries, {:ok, config}} =
        counting_queries(fn ->
          SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
        end)

      by_id = Map.new(config["targets"], &{&1["id"], &1["community"]})
      assert map_size(by_id) == 200
      assert Enum.all?(ruled, &(by_id[&1.uid] == "rule-community"))
      assert Enum.all?(unruled, &(by_id[&1.uid] == "profile-community"))

      assert [rule_audit] = resolution_audits(rule_secret, actor)
      assert rule_audit.outcome == :success
      assert rule_audit.consumer_id == "credential_rule:#{rule.id}"
      assert rule_audit.target_id == rule.id
      assert rule_audit.agent_id == agent_id
      assert rule_audit.metadata["resolution_count"] == 120

      assert [profile_audit] = resolution_audits(profile_secret, actor)
      assert profile_audit.outcome == :success
      assert profile_audit.consumer_id == "snmp_profile:#{profile.id}"
      assert profile_audit.target_kind == "device_set"
      assert profile_audit.target_id == profile_audit.metadata["device_set_sha256"]
      assert profile_audit.metadata["resolution_count"] == 80
      assert profile_audit.metadata["run_id"] == rule_audit.metadata["run_id"]

      sorted = unruled |> Enum.map(& &1.uid) |> Enum.sort()
      assert profile_audit.metadata["first_device_uid"] == hd(sorted)
      assert profile_audit.metadata["last_device_uid"] == List.last(sorted)

      # Measured 17: the reads of one page plus one audit and one version insert.
      assert queries <= 20,
             "compiling 200 devices behind two brokered secrets took #{queries} queries"

      assert {:ok, %{credential: %{community: "profile-community"}}} =
               CredentialResolver.resolve_for_device(hd(unruled).uid, actor)

      assert [single_audit] =
               profile_secret
               |> resolution_audits(actor)
               |> Enum.reject(&(&1.id == profile_audit.id))

      assert single_audit.target_kind == "device"
      assert single_audit.target_id == hd(unruled).uid
      refute Map.has_key?(single_audit.metadata, "resolution_count")
    end

    # Interface queries select devices through their interfaces. Every selected
    # device is delivered, past the page size, once each, and without the
    # devices marked inactive; the reads are per page, not per device.
    @tag :integration
    @tag timeout: 300_000
    test "an interface query delivers every in-service device past one page", %{actor: actor} do
      unique = System.unique_integer([:positive])
      gateway_id = "gw-interfaces-#{unique}"
      if_name = "uplink-#{unique}"

      devices =
        for _index <- 1..260 do
          device = create_gateway_device(actor, gateway_id)
          create_interface(actor, device, "ifindex:1", if_name)
          device
        end

      create_interface(actor, hd(devices), "ifindex:2", if_name)

      inactive = create_gateway_device(actor, gateway_id)
      create_interface(actor, inactive, "ifindex:1", if_name)
      {:ok, _inactive} = Device.mark_inactive(inactive, actor: actor)

      unmatched = create_gateway_device(actor, gateway_id)
      create_interface(actor, unmatched, "ifindex:1", "other-#{unique}")

      {queries, {:ok, pages}} =
        counting_queries(fn ->
          SNMPCompiler.reduce_target_pages(
            ~s(in:interfaces if_name:"#{if_name}"),
            actor,
            [],
            &{:cont, [&1 | &2]}
          )
        end)

      delivered = pages |> Enum.reverse() |> List.flatten() |> Enum.map(& &1.uid)

      assert length(delivered) == 260,
             "delivered #{length(delivered)} devices in #{length(pages)} pages"

      assert MapSet.new(delivered) == MapSet.new(devices, & &1.uid)
      assert length(pages) == 2

      # Two pages, each one interface read and one device read.
      assert queries == 4,
             "an interface query matching 261 devices took #{queries} queries"
    end
  end

  defp resolution_audits(secret, actor) do
    {:ok, audits} = CredentialSecretResolutionAudit.list_for_secret(secret.id, actor: actor)
    audits
  end

  defp create_interface(actor, device, interface_uid, if_name) do
    Interface
    |> Ash.Changeset.for_create(:create, %{
      timestamp: DateTime.truncate(DateTime.utc_now(), :second),
      device_id: device.uid,
      interface_uid: interface_uid,
      if_name: if_name
    })
    |> Ash.create!(actor: actor)
  end

  defp target_ids(config), do: MapSet.new(config["targets"], & &1["id"])
end
