defmodule ServiceRadar.SweepJobs.SweepResultsRedeliveryE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  describe "canonical availability ownership across redelivery" do
    setup do
      unique_id = System.unique_integer([:positive])
      actor = SystemActor.system(:sweep_results_ingestor)

      %{unique_id: unique_id, actor: actor, agent_id: "agent-guard-#{unique_id}"}
    end

    test "a batch whose payload lost its group id resolves the group from the execution",
         %{unique_id: unique_id, actor: actor, agent_id: agent_id} do
      # A redelivery or later chunk can lose the direct group ID. The persisted
      # execution FK remains authoritative for reporter expectation and policy.
      ip = "10.90.#{rem(unique_id, 200) + 1}.#{rem(unique_id, 200) + 1}"

      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "guard-#{unique_id}",
            ip: ip,
            hostname: "guard-#{unique_id}",
            discovery_sources: ["netbox"],
            tags: %{},
            is_available: true
          },
          actor: actor
        )
        |> Ash.create()

      {:ok, group} =
        SweepGroup
        |> Ash.Changeset.for_create(
          :create,
          %{name: "AllAgents #{unique_id}", partition: "default", agent_ids: []},
          actor: actor
        )
        |> Ash.create()

      execution_id = Ash.UUID.generate()

      results = [
        %{
          "host_ip" => ip,
          "hostname" => "guard-#{unique_id}",
          "available" => false,
          "last_sweep_time" => DateTime.to_iso8601(DateTime.utc_now())
        }
      ]

      # First pass carries the group id and creates the execution.
      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results(results, execution_id,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: "default",
                 config_version: "hash-#{unique_id}"
               )

      {:ok, first} = Ash.get(Device, device.uid, actor: actor)
      assert first.metadata["sweep_consecutive_failures"] == 1

      # A later chunk of the same execution drops it, as a redelivery would. It carries an
      # answer: within one execution only an answer changes the result, and the legacy
      # writers take it only from a reporter the group expects.
      later_chunk = Enum.map(results, &Map.put(&1, "available", true))

      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results(later_chunk, execution_id,
                 sweep_group_id: nil,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: "default",
                 config_version: "hash-#{unique_id}"
               )

      {:ok, reloaded} = Ash.get(Device, device.uid, actor: actor)

      assert reloaded.metadata["sweep_consecutive_failures"] == 0

      assert {:ok, row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, agent_id, actor: actor)

      assert row.is_available
      assert row.metadata["sweep_reporter_expectation"] == "expected"
      assert row.metadata["sweep_resolved_group_id"] == group.id
    end

    test "available sweep promotes a stronger IP class over a link-local or nil primary without swapping same-class IPv4",
         %{actor: actor} do
      unique_id = Ash.UUID.generate()
      agent_id = "promote-ip-agent-#{unique_id}"
      register_reporter!(actor, agent_id)

      suffix = System.unique_integer([:positive])
      hex = suffix |> rem(65_535) |> Integer.to_string(16) |> String.pad_leading(4, "0")
      link_local = "fe80::200:5eff:fe01:#{String.downcase(hex)}"
      promoted_ipv4 = "198.51.100.#{rem(suffix, 200) + 10}"
      nil_primary_ipv4 = "192.0.2.#{rem(suffix, 200) + 10}"
      private_ipv4 = "10.240.#{rem(div(suffix, 200), 250) + 1}.#{rem(suffix, 200) + 10}"
      public_alias_ipv4 = "203.0.113.#{rem(suffix, 200) + 10}"

      link_local_device = reporter_device!(actor, unique_id, "ll", true, ip: link_local)
      stamp_ip_provenance!(link_local_device.uid, "netprobe-census", DateTime.utc_now())

      {:ok, ll_alias} =
        DeviceAliasState.create_detected(
          %{
            device_id: link_local_device.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: promoted_ipv4,
            metadata: %{}
          },
          actor: actor
        )

      assert {:ok, _} =
               DeviceAliasState.record_sighting(ll_alias, %{confirm_threshold: 1}, actor: actor)

      nil_primary_device = reporter_device!(actor, unique_id, "nil", true, ip: nil)

      {:ok, nil_alias} =
        DeviceAliasState.create_detected(
          %{
            device_id: nil_primary_device.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: nil_primary_ipv4,
            metadata: %{}
          },
          actor: actor
        )

      assert {:ok, _} =
               DeviceAliasState.record_sighting(nil_alias, %{confirm_threshold: 1}, actor: actor)

      private_device = reporter_device!(actor, unique_id, "priv", true, ip: private_ipv4)
      stamp_ip_provenance!(private_device.uid, "mapper", DateTime.utc_now())

      {:ok, priv_alias} =
        DeviceAliasState.create_detected(
          %{
            device_id: private_device.uid,
            partition: "default",
            alias_type: :ip,
            alias_value: public_alias_ipv4,
            metadata: %{}
          },
          actor: actor
        )

      assert {:ok, _} =
               DeviceAliasState.record_sighting(priv_alias, %{confirm_threshold: 1}, actor: actor)

      group = reporter_group!(actor, unique_id, "promote-ip", [agent_id])

      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results(
                 [
                   available_result(promoted_ipv4),
                   available_result(nil_primary_ipv4),
                   available_result(public_alias_ipv4)
                 ],
                 Ash.UUID.generate(),
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: "default",
                 config_version: "promote-#{unique_id}"
               )

      promoted = reload_device!(actor, link_local_device.uid)
      assert promoted.ip == promoted_ipv4
      assert promoted.ip_source == "sweep"
      assert promoted.ip_seen_at

      promoted_from_nil = reload_device!(actor, nil_primary_device.uid)
      assert promoted_from_nil.ip == nil_primary_ipv4
      assert promoted_from_nil.ip_source == "sweep"
      assert promoted_from_nil.ip_seen_at

      # Same-class usable IPv4 (global 350 vs private 340) must NOT displace the stored IPv4.
      unchanged = reload_device!(actor, private_device.uid)
      assert unchanged.ip == private_ipv4
      assert unchanged.ip_source == "mapper"
    end

    test "unexpected reporter does not promote a stronger swept IP even for its availability_source_agent_id device",
         %{actor: actor} do
      unique_id = Ash.UUID.generate()
      expected_agent = "promote-expected-agent-#{unique_id}"
      unexpected_agent = "promote-unexpected-agent-#{unique_id}"
      Enum.each([expected_agent, unexpected_agent], &register_reporter!(actor, &1))

      suffix = System.unique_integer([:positive])
      hex = suffix |> rem(65_535) |> Integer.to_string(16) |> String.pad_leading(4, "0")
      link_local = "fe80::200:5eff:fe02:#{String.downcase(hex)}"
      detected_ipv4 = "198.51.100.#{rem(suffix, 200) + 10}"

      device =
        reporter_device!(actor, unique_id, "unexpected-ll", false,
          ip: link_local,
          availability_source_agent_id: unexpected_agent
        )

      stamp_ip_provenance!(device.uid, "netprobe-census", DateTime.utc_now())

      assert {:ok, detected_alias} =
               DeviceAliasState.create_detected(
                 %{
                   device_id: device.uid,
                   partition: "default",
                   alias_type: :ip,
                   alias_value: detected_ipv4,
                   metadata: %{}
                 },
                 actor: actor
               )

      group = reporter_group!(actor, unique_id, "unexpected-promote-ip", [expected_agent])

      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results(
                 [available_result(detected_ipv4)],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: unexpected_agent,
                 authenticated_agent_id: unexpected_agent,
                 authenticated_partition_id: "default",
                 config_version: "unexpected-promote-#{unique_id}"
               )

      reloaded = reload_device!(actor, device.uid)
      assert reloaded.metadata["sweep_last_available_at"]
      assert reloaded.ip == link_local
      assert reloaded.ip_source == "netprobe-census"

      assert {:ok, alias_after} = Ash.get(DeviceAliasState, detected_alias.id, actor: actor)
      assert alias_after.state == :detected

      assert {:ok, availability_row} =
               DeviceAgentAvailability.get_by_device_agent(
                 device.uid,
                 unexpected_agent,
                 actor: actor
               )

      assert availability_row.metadata["sweep_reporter_expectation"] == "unexpected"
    end
  end

  defp stamp_ip_provenance!(uid, source, seen_at) do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE platform.ocsf_devices SET ip_source = $2, ip_seen_at = $3 WHERE uid = $1",
        [uid, source, DateTime.to_naive(seen_at)]
      )

    :ok
  end
end
